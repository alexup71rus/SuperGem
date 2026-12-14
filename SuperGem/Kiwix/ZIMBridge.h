#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SGZIMArchiveInfo : NSObject
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, readonly) BOOL hasFullText;
@end

@interface SGZIMSearchHit : NSObject
@property (nonatomic, copy, readonly) NSString *title;
@property (nonatomic, copy, readonly) NSString *path;
@property (nonatomic, copy, readonly) NSString *text;
@end

@interface SGZIMBridge : NSObject
+ (nullable NSArray<SGZIMSearchHit *> *)sampleURL:(NSURL *)url
                                          limit:(NSInteger)limit
                                          error:(NSError **)error NS_SWIFT_NAME(sample(_:limit:));
+ (nullable SGZIMArchiveInfo *)inspectURL:(NSURL *)url
                                  error:(NSError **)error NS_SWIFT_NAME(inspect(_:));
+ (nullable NSArray<SGZIMSearchHit *> *)searchURL:(NSURL *)url
                                           query:(NSString *)query
                                           focus:(NSArray<NSString *> *)focus
                                           limit:(NSInteger)limit
                                           error:(NSError **)error NS_SWIFT_NAME(search(_:query:focus:limit:));
+ (nullable NSArray<SGZIMSearchHit *> *)readAtURL:(NSURL *)url
                                          titles:(NSArray<NSString *> *)titles
                                           focus:(NSArray<NSString *> *)focus
                                           error:(NSError **)error NS_SWIFT_NAME(read(_:titles:focus:));
+ (nullable NSArray<NSString *> *)titlesAtURL:(NSURL *)url
                                   byPrefixes:(NSArray<NSString *> *)prefixes
                                        error:(NSError **)error NS_SWIFT_NAME(titles(_:byPrefixes:));
+ (nullable NSArray<NSString *> *)suggestTitlesAtURL:(NSURL *)url
                                            prefixes:(NSArray<NSString *> *)prefixes
                                               error:(NSError **)error NS_SWIFT_NAME(suggestTitles(_:prefixes:));
@end

NS_ASSUME_NONNULL_END
