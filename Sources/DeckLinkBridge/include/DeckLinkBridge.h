//  DeckLinkBridge.h
//  Thin Objective-C wrapper around the Blackmagic DeckLink SDK so Swift can
//  capture from and play out to DeckLink / UltraStudio devices.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// A DeckLink sub-device (one connector set / profile).
@interface DLDeviceInfo : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) BOOL supportsCapture;
@property (nonatomic, readonly) BOOL supportsPlayback;
@property (nonatomic, readonly) NSInteger maxAudioChannels;
/// YES if this output can send fill + key on two connectors (for a switcher to key).
@property (nonatomic, readonly) BOOL supportsExternalKeying;
@end

/// A video mode (e.g. 2160p29.97).
@interface DLVideoFormat : NSObject
@property (nonatomic, readonly) uint32_t displayMode;   // BMDDisplayMode four-char code
@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
@property (nonatomic, readonly) int64_t frameDuration;  // e.g. 1001
@property (nonatomic, readonly) int64_t timeScale;      // e.g. 30000
@end

@interface DLDeckLink : NSObject
/// YES when Blackmagic Desktop Video (DeckLinkAPI.framework) is installed.
+ (BOOL)isDriverInstalled;
+ (nullable NSString *)driverVersion;
+ (NSArray<DLDeviceInfo *> *)devices;
@end

// MARK: - Capture

@protocol DLCaptureDelegate <NSObject>
/// Called on a DeckLink thread when the detected input format changes.
- (void)captureDidChangeFormat:(DLVideoFormat *)format NS_SWIFT_NAME(captureDidChangeFormat(_:));
/// Called on a DeckLink thread for every captured frame.
/// pixelBuffer is a v210 (kCVPixelFormatType_422YpCbCr10) IOSurface-backed buffer.
/// audio is interleaved signed 32-bit integer samples, `audioChannels` per sample frame.
- (void)captureDidReceiveFrame:(CVPixelBufferRef)pixelBuffer
                     hasSignal:(BOOL)hasSignal
                      timecode:(nullable NSString *)timecode
                         audio:(nullable const int32_t *)audio
             audioSampleFrames:(NSInteger)audioSampleFrames
                 audioChannels:(NSInteger)audioChannels
    NS_SWIFT_NAME(captureDidReceiveFrame(_:hasSignal:timecode:audio:audioSampleFrames:audioChannels:));
- (void)captureDidReportError:(NSString *)message NS_SWIFT_NAME(captureDidReportError(_:));
@end

@interface DLCapture : NSObject
- (nullable instancetype)initWithDeviceIdentifier:(NSString *)identifier;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, weak, nullable) id<DLCaptureDelegate> delegate;
@property (nonatomic, readonly, nullable) DLVideoFormat *currentFormat;
@property (nonatomic, readonly, copy) NSString *deviceName;
/// Starts capture with automatic input format detection. audioChannels must be 2, 8 or 16.
- (BOOL)startWithAudioChannels:(NSInteger)audioChannels error:(NSError **)error NS_SWIFT_NAME(start(withAudioChannels:));
- (void)stop;
@end

// MARK: - Playout

@class DLPlayout;

@protocol DLPlayoutDelegate <NSObject>
/// Called on a DeckLink thread each time a scheduled frame finishes. Schedule more frames here.
- (void)playoutFrameCompleted:(DLPlayout *)playout late:(BOOL)late dropped:(BOOL)dropped NS_SWIFT_NAME(playoutFrameCompleted(_:late:dropped:));
@end

@interface DLPlayout : NSObject
- (nullable instancetype)initWithDeviceIdentifier:(NSString *)identifier;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, weak, nullable) id<DLPlayoutDelegate> delegate;
@property (nonatomic, readonly, copy) NSString *deviceName;
@property (nonatomic, readonly) int64_t frameDuration;
@property (nonatomic, readonly) int64_t timeScale;
@property (nonatomic, readonly) uint32_t bufferedFrameCount;
@property (nonatomic, readonly) BOOL isRunning;

/// Enables video + audio output (48 kHz, 32-bit, audioChannels = 2, 8 or 16).
- (BOOL)enableWithDisplayMode:(uint32_t)displayMode audioChannels:(NSInteger)audioChannels error:(NSError **)error NS_SWIFT_NAME(enable(withDisplayMode:audioChannels:));
/// Queues one frame (v210 IOSurface buffer) plus its audio (interleaved int32, audioChannels wide).
- (BOOL)scheduleFrame:(CVPixelBufferRef)pixelBuffer
                audio:(nullable const int32_t *)audio
    audioSampleFrames:(NSInteger)audioSampleFrames NS_SWIFT_NAME(scheduleFrame(_:audio:audioSampleFrames:));
/// Enables BGRA fill + key output (no audio) using the first of `displayModes` the device supports.
/// Frames passed to scheduleFrame must then be 32BGRA, premultiplied, at frameWidth x frameHeight.
- (BOOL)enableExternalKeyWithDisplayModes:(NSArray<NSNumber *> *)displayModes error:(NSError **)error
    NS_SWIFT_NAME(enableExternalKey(withDisplayModes:));
@property (nonatomic, readonly) uint32_t activeDisplayMode;
@property (nonatomic, readonly) NSInteger frameWidth;
@property (nonatomic, readonly) NSInteger frameHeight;

/// Starts scheduled playback after some frames have been queued (preroll).
- (BOOL)startPlayback:(NSError **)error NS_SWIFT_NAME(startPlayback());
- (void)stop;
@end

NS_ASSUME_NONNULL_END
