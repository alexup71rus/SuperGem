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
+ (nullable SGZIMArchiveInfo *)inspectURL:(NSURL *)url
                                  error:(NSError **)error NS_SWIFT_NAME(inspect(_:));
+ (nullable NSArray<SGZIMSearchHit *> *)searchURL:(NSURL *)url
                                           query:(NSString *)query
                                           limit:(NSInteger)limit
                                           error:(NSError **)error NS_SWIFT_NAME(search(_:query:limit:));
+ (nullable NSArray<NSString *> *)suggestTitlesAtURL:(NSURL *)url
                                            prefixes:(NSArray<NSString *> *)prefixes
                                               error:(NSError **)error NS_SWIFT_NAME(suggestTitles(_:prefixes:));
@end

NS_ASSUME_NONNULL_END
