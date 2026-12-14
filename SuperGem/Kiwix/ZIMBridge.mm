#import "ZIMBridge.h"

#include <algorithm>
#include <memory>
#include <string>
#include <libxml/HTMLparser.h>
#include <zim/archive.h>
#include <zim/error.h>
#include <zim/item.h>
#include <zim/search.h>
#include <zim/search_iterator.h>
#include <zim/suggestion.h>

@interface SGZIMArchiveInfo ()
- (instancetype)initWithTitle:(NSString *)title hasFullText:(BOOL)hasFullText;
@end

@implementation SGZIMArchiveInfo
- (instancetype)initWithTitle:(NSString *)title hasFullText:(BOOL)hasFullText {
    self = [super init];
    if (self) {
        _title = [title copy];
        _hasFullText = hasFullText;
    }
    return self;
}
@end

@interface SGZIMSearchHit ()
- (instancetype)initWithTitle:(NSString *)title path:(NSString *)path text:(NSString *)text;
@end

@implementation SGZIMSearchHit
- (instancetype)initWithTitle:(NSString *)title path:(NSString *)path text:(NSString *)text {
    self = [super init];
    if (self) {
        _title = [title copy];
        _path = [path copy];
        _text = [text copy];
    }
    return self;
}
@end

@interface SGZIMPassage : NSObject
@property(nonatomic, copy) NSString *heading;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, copy) NSString *label;
@property(nonatomic) NSInteger score;
@end

@implementation SGZIMPassage
@end

namespace {
constexpr zim::size_type maxExcerptBytes = 384 * 1024;
constexpr NSUInteger maxExcerptLength = 750;

NSString *utf8(const std::string& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                   length:value.size()
                                 encoding:NSUTF8StringEncoding] ?: @"";
}

NSString *compactText(NSString *text) {
    static NSRegularExpression *spacing;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        spacing = [NSRegularExpression regularExpressionWithPattern:@"[\\s\\p{Cc}\\p{Cf}]+"
                                                             options:0 error:nullptr];
    });
    text = [spacing stringByReplacingMatchesInString:text options:0
                                               range:NSMakeRange(0, text.length)
                                        withTemplate:@" "];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

NSString *clip(NSString *text, NSUInteger limit) {
    if (text.length <= limit) return text;
    if (limit < 2) return @"";
    NSUInteger end = [text rangeOfComposedCharacterSequenceAtIndex:limit - 1].location;
    NSString *prefix = [text substringToIndex:end];
    NSRange sentence = [prefix rangeOfString:@". " options:NSBackwardsSearch];
    if (sentence.location != NSNotFound && sentence.location > end / 2) {
        return [prefix substringToIndex:sentence.location + 1];
    }
    NSRange space = [prefix rangeOfString:@" " options:NSBackwardsSearch];
    if (space.location != NSNotFound && space.location > end / 2) {
        prefix = [prefix substringToIndex:space.location];
    }
    return [prefix stringByAppendingString:@"…"];
}

bool isTag(const xmlNode *node, const char *name) {
    return node && xmlStrEqual(node->name, BAD_CAST name);
}

bool hasClass(const xmlNode *node, const char *name) {
    for (const xmlAttr *property = node->properties; property; property = property->next) {
        if (!xmlStrEqual(property->name, BAD_CAST "class") || !property->children
            || !property->children->content) continue;
        std::string classes(reinterpret_cast<const char *>(property->children->content));
        return (" " + classes + " ").find(std::string(" ") + name + " ") != std::string::npos;
    }
    return false;
}

bool skip(const xmlNode *node) {
    return isTag(node, "script") || isTag(node, "style") || isTag(node, "head")
        || isTag(node, "noscript") || isTag(node, "template") || isTag(node, "iframe")
        || isTag(node, "svg") || isTag(node, "footer") || isTag(node, "nav")
        || hasClass(node, "reference") || hasClass(node, "reflist") || hasClass(node, "references")
        || hasClass(node, "mw-editsection") || hasClass(node, "hatnote")
        || hasClass(node, "navbox") || hasClass(node, "catlinks") || hasClass(node, "thumb")
        || hasClass(node, "ambox") || hasClass(node, "noprint");
}

void appendText(const xmlNode *node, std::string& text, bool listSeparators) {
    for (; node; node = node->next) {
        if (node->type == XML_TEXT_NODE || node->type == XML_CDATA_SECTION_NODE) {
            if (node->content) text.append(reinterpret_cast<const char *>(node->content));
            continue;
        }
        if (node->type != XML_ELEMENT_NODE || skip(node) || isTag(node, "table")) continue;
        bool block = isTag(node, "p") || isTag(node, "div") || isTag(node, "li");
        if (block) text.push_back(' ');
        if (isTag(node, "br")) text.append(listSeparators ? "; " : " ");
        appendText(node->children, text, listSeparators);
        if (isTag(node, "li") && listSeparators) text.append("; ");
        else if (block) text.push_back(' ');
    }
}

NSString *nodeText(const xmlNode *node, bool listSeparators = false) {
    std::string text;
    appendText(node->children, text, listSeparators);
    return compactText(utf8(text));
}

// Headings retain their section and labeled table rows retain their values.
void collectPassages(const xmlNode *node, NSMutableArray<SGZIMPassage *> *body, NSMutableArray<SGZIMPassage *> *rows,
                     NSString * __strong &heading, bool inTable = false) {
    SGZIMPassage *listBlock = nil;
    for (; node; node = node->next) {
        if (node->type != XML_ELEMENT_NODE || skip(node)) continue;
        if (!isTag(node, "li")) listBlock = nil;
        if (isTag(node, "h2") || isTag(node, "h3") || isTag(node, "h4") || isTag(node, "h5")) {
            heading = nodeText(node);
            continue;
        }
        if (isTag(node, "tr") && inTable) {
            NSMutableArray<NSString *> *values = [NSMutableArray array];
            NSString *label = @"";
            for (const xmlNode *cell = node->children; cell; cell = cell->next) {
                if (isTag(cell, "th") && !label.length) label = nodeText(cell);
                if (isTag(cell, "td")) {
                    NSString *value = [nodeText(cell, true) stringByTrimmingCharactersInSet:
                        [NSCharacterSet characterSetWithCharactersInString:@" ;"]];
                    if (value.length) [values addObject:value];
                }
            }
            if (values.count && label.length) {
                SGZIMPassage *row = [SGZIMPassage new];
                row.heading = heading;
                row.label = label;
                row.text = [values componentsJoinedByString:@" · "];
                [rows addObject:row];
            }
            continue;
        }
        // Keep adjacent entries from the same list together. Ranking isolated
        // items loses relationships and can promote an unrelated single match.
        if (!inTable && isTag(node, "li")) {
            NSString *text = nodeText(node);
            if (!text.length) continue;
            if (listBlock && listBlock.text.length + text.length + 1 <= 360) {
                listBlock.text = [NSString stringWithFormat:@"%@\n%@", listBlock.text, text];
            } else {
                listBlock = [SGZIMPassage new];
                listBlock.heading = heading;
                listBlock.label = @"";
                listBlock.text = text;
                [body addObject:listBlock];
            }
            continue;
        }
        if (!inTable && (isTag(node, "p") || isTag(node, "dd"))) {
            NSString *text = nodeText(node);
            // A standalone label introducing a list is not an excerpt.
            if (text.length >= 16 && ![text hasSuffix:@":"]) {
                SGZIMPassage *passage = [SGZIMPassage new];
                passage.heading = heading;
                passage.text = text;
                passage.label = @"";
                [body addObject:passage];
            }
            continue;
        }
        collectPassages(node->children, body, rows, heading, inTable || isTag(node, "table"));
    }
}

NSArray<NSString *> *words(NSString *text) {
    NSArray *terms = [[text lowercaseString] componentsSeparatedByCharactersInSet:
        [NSCharacterSet.alphanumericCharacterSet invertedSet]];
    return [terms filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *word, NSDictionary *) {
        return word.length >= 3;
    }]];
}

NSInteger relevance(NSArray<NSString *> *focus, NSString *text) {
    if (!focus.count || !text.length) return 0;
    NSArray<NSString *> *tokens = words([text stringByReplacingOccurrencesOfString:@"ё" withString:@"е"]);
    NSInteger score = 0;
    for (NSString *term in focus) {
        for (NSString *token in tokens) {
            if ([term isEqualToString:token]) {
                score += 4;
                break;
            }
            // Short Russian nouns and names can change the final vowel in a question.
            if (term.length == 4 && token.length == 4 && [term commonPrefixWithString:token options:0].length == 3 &&
                (([term hasSuffix:@"у"] && [token hasSuffix:@"а"]) ||
                 ([term hasSuffix:@"ю"] && [token hasSuffix:@"я"]))) {
                score += 3;
                break;
            }
            if (term.length >= 5 && token.length >= 5) {
                NSUInteger prefixLength = [term commonPrefixWithString:token options:0].length;
                if (prefixLength >= 4 && MAX(term.length, token.length) - prefixLength <= 3) {
                    score += 3;
                    break;
                }
            }
        }
    }
    return score;
}

NSString *passageWindow(NSString *text, NSArray<NSString *> *focus, NSUInteger limit) {
    if (text.length <= limit || !focus.count) return text;

    __block NSUInteger start = 0;
    __block NSInteger bestScore = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationBySentences
                          usingBlock:^(NSString *sentence, NSRange range, NSRange, BOOL *) {
        NSInteger score = relevance(focus, sentence);
        if (score > bestScore) {
            bestScore = score;
            start = range.location;
        }
    }];
    return [text substringFromIndex:start];
}

NSString *articleExcerpt(const zim::Item& item, NSArray<NSString *> *focus, bool preferLead) {
    auto mime = item.getMimetype();
    bool html = mime.compare(0, 9, "text/html") == 0 || mime == "application/xhtml+xml";
    if (!html && mime.compare(0, 10, "text/plain") != 0) return @"";

    auto content = item.getData(0, std::min(item.getSize(), maxExcerptBytes));
    if (content.size() == 0) return @"";
    if (!html) {
        size_t length = content.size();
        NSString *text = nil;
        // A bounded read can stop halfway through a UTF-8 scalar.
        for (size_t dropped = 0; dropped < 4 && dropped < length && !text; ++dropped) {
            text = [[NSString alloc] initWithBytes:content.data()
                                            length:length - dropped encoding:NSUTF8StringEncoding];
        }
        return text ? clip(compactText(text), maxExcerptLength) : @"";
    }

    constexpr int options = HTML_PARSE_RECOVER | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING
        | HTML_PARSE_NONET | HTML_PARSE_NODEFDTD;
    std::unique_ptr<xmlDoc, decltype(&xmlFreeDoc)> document(
        htmlReadMemory(content.data(), static_cast<int>(content.size()), nullptr, "UTF-8", options), xmlFreeDoc);
    if (!document) return @"";

    NSMutableArray<SGZIMPassage *> *body = [NSMutableArray array];
    NSMutableArray<SGZIMPassage *> *rows = [NSMutableArray array];
    NSString *heading = @"";
    collectPassages(xmlDocGetRootElement(document.get()), body, rows, heading);
    SGZIMPassage *lead = body.firstObject;
    if (!lead && !rows.count) return clip(nodeText(xmlDocGetRootElement(document.get())), maxExcerptLength);

    SGZIMPassage *best = nil;
    SGZIMPassage *additional = nil;
    NSInteger bestScore = 0;
    for (SGZIMPassage *passage in body) {
        if (passage == lead) continue;
        if ([passage.text caseInsensitiveCompare:passage.heading] == NSOrderedSame) continue;
        if (!additional && ![passage.text isEqualToString:lead.text]) additional = passage;
        NSInteger score = relevance(focus, passage.heading) * 4 + relevance(focus, passage.text);
        if (score > bestScore) {
            best = passage;
            bestScore = score;
        }
    }

    for (SGZIMPassage *row in rows) {
        row.score = 4 * relevance(focus, row.label) + relevance(focus, row.text);
    }
    NSArray<SGZIMPassage *> *rankedRows = [rows sortedArrayWithOptions:NSSortStable
                                               usingComparator:^NSComparisonResult(SGZIMPassage *left, SGZIMPassage *right) {
        if (left.score > right.score) return NSOrderedAscending;
        if (left.score < right.score) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSUInteger remaining = maxExcerptLength;
    auto addLine = [&](NSString *text, NSUInteger limit) {
        if (remaining < 20 || text.length == 0) return;
        NSString *line = clip(text, std::min(limit, remaining - 1));
        [lines addObject:line];
        remaining -= line.length + 1;
    };

    NSInteger rowScore = rankedRows.firstObject.score;
    auto addPassage = [&](SGZIMPassage *passage, NSUInteger limit) {
        if (!passage) return;
        NSString *text = passage == lead ? passage.text : passageWindow(passage.text, focus, limit);
        NSString *line = passage.heading.length
            ? [NSString stringWithFormat:@"%@\n%@", passage.heading, text] : text;
        addLine(line, limit);
    };
    auto addRow = [&](SGZIMPassage *row) {
        if (!row) return;
        addLine([NSString stringWithFormat:@"%@: %@", row.label, row.text], 245);
    };
    addPassage(lead, rows.count || best ? (preferLead ? 325 : 235) : maxExcerptLength);
    // When the infobox and a list share a heading, the list usually carries
    // the details (e.g. what each person did) missing from the summary row.
    const bool detailedList = best && [best.text containsString:@"\n"] &&
        [rankedRows.firstObject.label caseInsensitiveCompare:best.heading] == NSOrderedSame;
    const bool preferRow = rowScore > 0 && (rowScore > bestScore || (rowScore == bestScore && !detailedList));
    if (preferRow) addRow(rankedRows.firstObject);
    else if (best) addPassage(best, 410);
    else if (!rows.count && lead.text.length < 240) addPassage(additional, 410);
    for (SGZIMPassage *row in rankedRows) {
        if (row == rankedRows.firstObject && preferRow) continue;
        if (remaining < 55 || lines.count >= 10) break;
        if (std::max(rowScore, bestScore) >= 12 && row.score == 0) continue;
        if (row.text.length > 180 && relevance(focus, row.label) == 0) continue;
        addRow(row);
    }
    return [lines componentsJoinedByString:@"\n"];
}

void addHit(NSMutableArray<SGZIMSearchHit *> *hits, NSMutableSet<NSString *> *seen,
            const zim::Entry& entry, NSArray<NSString *> *focus, bool preferLead) {
    try {
        auto resolved = entry;
        for (size_t hop = 0; hop < 8 && resolved.isRedirect(); ++hop) {
            resolved = resolved.getRedirectEntry();
        }
        if (resolved.isRedirect()) return;
        auto item = resolved.getItem();
        // Use the canonical item path to deduplicate aliases and redirects.
        NSString *path = utf8(item.getPath());
        if (!path.length || [seen containsObject:path]) return;
        NSString *title = clip(compactText(utf8(resolved.getTitle())), 240);
        NSString *excerpt = articleExcerpt(item, focus, preferLead);
        if (!excerpt.length) return;
        [seen addObject:path];
        [hits addObject:[[SGZIMSearchHit alloc] initWithTitle:title.length ? title : path
                                                       path:path text:excerpt]];
    } catch (const zim::InvalidType&) {
        // Skip unusable entries.
    } catch (const zim::EntryNotFound&) {
        // Skip broken redirects.
    }
}

void archiveError(NSError **error, NSInteger code, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:@"SuperGem.ZIM" code:code
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
}
}

@implementation SGZIMBridge
+ (void)load {
    // The system libxml2 initializes its thread support before background searches.
    xmlInitParser();
}

+ (SGZIMArchiveInfo *)inspectURL:(NSURL *)url error:(NSError **)error {
    const char *filePath = url.fileURL ? url.fileSystemRepresentation : nullptr;
    try {
        if (filePath) {
            zim::Archive archive(filePath);
            NSString *title = @"";
            try {
                title = clip(compactText(utf8(archive.getMetadata("Title"))), 240);
            } catch (const zim::EntryNotFound&) {
                // Older archives can omit the Title metadata.
            }
            return [[SGZIMArchiveInfo alloc] initWithTitle:title hasFullText:archive.hasFulltextIndex()];
        }
    } catch (...) {
        // Do not let a native exception unwind into Swift.
    }
    archiveError(error, 1, @"Не удалось открыть ZIM-архив. Проверьте, что файл загружен полностью.");
    return nil;
}

+ (NSArray<SGZIMSearchHit *> *)sampleURL:(NSURL *)url limit:(NSInteger)limit error:(NSError **)error {
    try {
        if (url.fileURL && url.fileSystemRepresentation) {
            zim::Archive archive(url.fileSystemRepresentation);
            NSInteger count = std::clamp<NSInteger>(limit, 0, 16);
            NSMutableArray<SGZIMSearchHit *> *hits = [NSMutableArray array];
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (NSInteger i = 0; i < count * 2 && hits.count < (NSUInteger)count; ++i) {
                @autoreleasepool {
                    try {
                        addHit(hits, seen, archive.getRandomEntry(), @[], true);
                    } catch (const zim::EntryNotFound&) {
                        break;
                    }
                }
            }
            return hits;
        }
    } catch (...) {
        // Never allow libzim exceptions to cross the Objective-C boundary.
    }
    archiveError(error, 5, @"Не удалось подобрать статьи для игры.");
    return nil;
}

+ (NSArray<SGZIMSearchHit *> *)searchURL:(NSURL *)url query:(NSString *)query
                                focus:(NSArray<NSString *> *)focus limit:(NSInteger)limit error:(NSError **)error {
    if (limit <= 0 || query.length == 0) {
        return @[];
    }
    const char *filePath = url.fileURL ? url.fileSystemRepresentation : nullptr;
    try {
        if (filePath) {
            zim::Archive archive(filePath);
            int count = static_cast<int>(std::min<NSInteger>(limit, 20));
            NSMutableArray<SGZIMSearchHit *> *hits = [NSMutableArray arrayWithCapacity:count];
            NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:count];
            const std::string terms(query.UTF8String);
            if (archive.hasFulltextIndex()) {
                auto results = zim::Searcher(archive).search(zim::Query(terms)).getResults(0, count);
                for (auto match = results.begin(); match != results.end(); ++match) {
                    @autoreleasepool { addHit(hits, seen, *match, focus, false); }
                }
            } else {
                auto suggestions = zim::SuggestionSearcher(archive).suggest(terms).getResults(0, count);
                for (auto match = suggestions.begin(); match != suggestions.end(); ++match) {
                    @autoreleasepool { addHit(hits, seen, match.getEntry(), focus, true); }
                }
            }
            return [hits copy];
        }
    } catch (...) {
        // Corruption can surface while opening the archive, searching or reading a result.
    }
    archiveError(error, 2, @"Не удалось выполнить поиск в ZIM-архиве. Возможно, файл повреждён.");
    return nil;
}


+ (NSArray<SGZIMSearchHit *> *)readAtURL:(NSURL *)url titles:(NSArray<NSString *> *)titles
                                  focus:(NSArray<NSString *> *)focus error:(NSError **)error {
    const char *path = url.fileURL ? url.fileSystemRepresentation : nullptr;
    if (!path) {
        archiveError(error, 2, @"Не удалось прочитать статью в ZIM-архиве.");
        return nil;
    }
    try {
        zim::Archive archive(path);
        NSMutableArray<SGZIMSearchHit *> *hits = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSString *title in titles) {
            @autoreleasepool {
                try {
                    addHit(hits, seen, archive.getEntryByTitle(title.UTF8String), focus, true);
                } catch (const zim::EntryNotFound&) {
                    // Ignore a candidate missing from the title listing.
                }
            }
        }
        return hits;
    } catch (...) {
        archiveError(error, 2, @"Не удалось прочитать статью в ZIM-архиве.");
        return nil;
    }
}

+ (NSArray<NSString *> *)titlesAtURL:(NSURL *)url byPrefixes:(NSArray<NSString *> *)prefixes
                               error:(NSError **)error {
    const char *path = url.fileURL ? url.fileSystemRepresentation : nullptr;
    if (!path) {
        archiveError(error, 2, @"Не удалось прочитать список заголовков в ZIM-архиве.");
        return nil;
    }
    try {
        zim::Archive archive(path);
        NSMutableOrderedSet<NSString *> *titles = [NSMutableOrderedSet orderedSet];
        for (NSString *prefix in prefixes) {
            @autoreleasepool {
                auto entries = archive.findByTitle(prefix.UTF8String);
                size_t count = 0;
                for (const auto& entry : entries) {
                    [titles addObject:utf8(entry.getTitle())];
                    if (++count == 64) break;
                }
            }
        }
        return titles.array;
    } catch (...) {
        archiveError(error, 2, @"Не удалось прочитать список заголовков в ZIM-архиве.");
        return nil;
    }
}

+ (NSArray<NSString *> *)suggestTitlesAtURL:(NSURL *)url prefixes:(NSArray<NSString *> *)prefixes
                                    error:(NSError **)error {
    const char *filePath = url.fileURL ? url.fileSystemRepresentation : nullptr;
    try {
        if (filePath) {
            zim::Archive archive(filePath);
            zim::SuggestionSearcher searcher(archive);
            NSMutableOrderedSet<NSString *> *titles = [NSMutableOrderedSet orderedSet];
            for (NSString *prefix in prefixes) {
                auto suggestions = searcher.suggest(prefix.UTF8String).getResults(0, 20);
                for (auto match = suggestions.begin(); match != suggestions.end(); ++match) {
                    [titles addObject:utf8(match.getEntry().getTitle())];
                }
            }
            return titles.array;
        }
    } catch (...) {
        // Suggestion indexes can fail independently of the full-text index.
    }
    archiveError(error, 2, @"Не удалось выполнить поиск в ZIM-архиве. Возможно, файл повреждён.");
    return nil;
}
@end
