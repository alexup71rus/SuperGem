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

namespace {
constexpr zim::size_type maxExcerptBytes = 128 * 1024;
constexpr zim::size_type maxSnippetArticleBytes = 1024 * 1024;
constexpr NSUInteger maxExcerptLength = 500;
constexpr NSUInteger maxTableExcerptLength = 550;

NSString *utf8(const std::string& value) {
    return [[NSString alloc] initWithBytes:value.data()
                                   length:value.size()
                                 encoding:NSUTF8StringEncoding] ?: @"";
}

NSString *compactText(NSString *text, NSUInteger limit) {
    static NSRegularExpression *spacing;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        spacing = [NSRegularExpression regularExpressionWithPattern:@"[\\s\\p{Cc}]+"
                                                             options:0 error:nullptr];
    });
    text = [spacing stringByReplacingMatchesInString:text options:0
                                               range:NSMakeRange(0, text.length)
                                        withTemplate:@" "];
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length <= limit) {
        return text;
    }
    // Cut at the start of the character that would exceed the UTF-16 budget.
    NSUInteger end = [text rangeOfComposedCharacterSequenceAtIndex:limit - 1].location;
    return [[text substringToIndex:end] stringByAppendingString:@"…"];
}

bool isTag(const xmlNode *node, const char *name) {
    return node && xmlStrEqual(node->name, BAD_CAST name);
}

struct Paragraph {
    size_t start = 0;
    size_t length = 0;
};

void appendHTMLText(const xmlNode *node, std::string& text, Paragraph *lead) {
    for (; node; node = node->next) {
        if (node->type == XML_TEXT_NODE || node->type == XML_CDATA_SECTION_NODE) {
            if (node->content) {
                text.append(reinterpret_cast<const char *>(node->content));
            }
        } else if (node->type == XML_ELEMENT_NODE && !isTag(node, "script")
                   && !isTag(node, "style") && !isTag(node, "head")
                   && !isTag(node, "noscript") && !isTag(node, "template")
                   && !isTag(node, "iframe") && !isTag(node, "svg")
                   && !isTag(node, "footer") && !isTag(node, "nav")) {
            bool block = isTag(node, "p") || isTag(node, "div") || isTag(node, "br")
                || isTag(node, "li") || isTag(node, "tr") || isTag(node, "td")
                || isTag(node, "h1") || isTag(node, "h2") || isTag(node, "h3");
            if (block) {
                text.push_back(' ');
            }
            // Keep field names and values together even after whitespace normalization.
            if (isTag(node, "td") && isTag(xmlPreviousElementSibling(const_cast<xmlNode *>(node)), "th")) {
                text.append(": ");
            }
            size_t start = text.size();
            appendHTMLText(node->children, text, isTag(node, "table") ? nullptr : lead);
            if (lead && lead->length == 0 && isTag(node, "p") && text.size() - start > 40) {
                *lead = {start, text.size() - start};
            }
            if (isTag(node, "tr") && text.size() > start + 1) {
                text.append(" | ");
            } else if (block) {
                text.push_back(' ');
            }
        }
    }
}

NSString *plainExcerpt(const char *data, size_t size, bool html, bool preferLead = false) {
    if (!data || size == 0) {
        return @"";
    }
    size = std::min<size_t>(size, maxExcerptBytes);
    // A bounded read may end halfway through a UTF-8 scalar.
    size_t last = size - 1;
    while (last > 0 && (static_cast<unsigned char>(data[last]) & 0xC0) == 0x80) {
        --last;
    }
    auto byte = static_cast<unsigned char>(data[last]);
    size_t expected = byte < 0x80 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4;
    if (size - last < expected) {
        size = last;
    }
    if (size == 0) {
        return @"";
    }
    if (!html) {
        return compactText(utf8(std::string(data, size)), maxExcerptLength);
    }

    constexpr int options = HTML_PARSE_RECOVER | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING
        | HTML_PARSE_NONET | HTML_PARSE_NODEFDTD;
    std::unique_ptr<xmlDoc, decltype(&xmlFreeDoc)> document(
        htmlReadMemory(data, static_cast<int>(size), nullptr, "UTF-8", options), xmlFreeDoc);
    if (!document) {
        return @"";
    }
    std::string text;
    Paragraph lead;
    appendHTMLText(xmlDocGetRootElement(document.get()), text, preferLead ? &lead : nullptr);
    if (lead.length && lead.start > 120) {
        // Put the first paragraph ahead of a long infobox, keeping room for its facts.
        NSString *paragraph = compactText(utf8(text.substr(lead.start, lead.length)), 180);
        NSString *prefix = utf8(text.substr(0, lead.start));
        // Budget after removing empty table rows and separators, so a last
        // value such as a date range does not get cut off halfway.
        NSString *clean = compactText([NSString stringWithFormat:@"%@ | %@", paragraph, prefix], 720);
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        NSUInteger used = 0;
        for (NSString *part in [clean componentsSeparatedByString:@"|"]) {
            NSString *line = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (line.length == 0) continue;
            if (used + line.length > maxTableExcerptLength && used > 400) break;
            [lines addObject:compactText(line, maxTableExcerptLength - used)];
            used += lines.lastObject.length + 1;
            if (used >= maxTableExcerptLength) break;
        }
        return [lines componentsJoinedByString:@"\n"];
    }
    return compactText(utf8(text), maxExcerptLength);
}

NSString *articleExcerpt(const zim::Item& item) {
    auto mime = item.getMimetype();
    bool html = mime.compare(0, 9, "text/html") == 0 || mime == "application/xhtml+xml";
    if (!html && mime.compare(0, 10, "text/plain") != 0) {
        return @"";
    }
    auto content = item.getData(0, std::min(item.getSize(), maxExcerptBytes));
    return plainExcerpt(content.data(), content.size(), html, true);
}

void addHit(NSMutableArray<SGZIMSearchHit *> *hits, NSMutableSet<NSString *> *seen,
            const zim::Entry& entry, const zim::SearchIterator *fullTextMatch = nullptr) {
    NSString *path = utf8(entry.getPath());
    if (path.length == 0 || [seen containsObject:path]) {
        return;
    }
    [seen addObject:path];
    NSString *title = compactText(utf8(entry.getTitle()), 240);
    NSString *excerpt = @"";
    try {
        auto item = entry.getItem(true);
        // libzim may read an entire article when it computes an indexed snippet.
        // For large entries, extract a bounded lead instead.
        if (fullTextMatch && item.getSize() <= maxSnippetArticleBytes) {
            auto snippet = fullTextMatch->getSnippet();
            // Without a highlighted match, libzim can emit page furniture such as categories.
            if (snippet.find("<b>") != std::string::npos) {
                excerpt = plainExcerpt(snippet.data(), snippet.size(), true);
            }
        }
        if (excerpt.length == 0) {
            excerpt = articleExcerpt(item);
        }
    } catch (const zim::InvalidType&) {
        // A broken redirect can still contribute its matching title.
    }
    [hits addObject:[[SGZIMSearchHit alloc] initWithTitle:title.length ? title : path
                                                   path:path text:excerpt]];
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
                title = compactText(utf8(archive.getMetadata("Title")), 240);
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

+ (NSArray<SGZIMSearchHit *> *)searchURL:(NSURL *)url query:(NSString *)query
                                limit:(NSInteger)limit error:(NSError **)error {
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
                    addHit(hits, seen, *match, &match);
                }
            } else {
                auto suggestions = zim::SuggestionSearcher(archive).suggest(terms).getResults(0, count);
                for (auto match = suggestions.begin(); match != suggestions.end(); ++match) {
                    addHit(hits, seen, match.getEntry());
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
