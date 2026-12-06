//  DLBridge.mm
//  Objective-C++ implementation of the DeckLink wrapper.

#import "DeckLinkBridge.h"
#include "DeckLinkAPI.h"
#include <atomic>
#include <mutex>
#include <vector>
#include <string.h>

static bool IIDEquals(REFIID a, REFIID b) { return memcmp(&a, &b, sizeof(REFIID)) == 0; }

static NSError *DLError(NSString *message, HRESULT hr) {
    return [NSError errorWithDomain:@"DeckLinkBridge"
                               code:(NSInteger)hr
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSString *TakeCFString(CFStringRef s) {
    if (!s) return nil;
    return (__bridge_transfer NSString *)s;
}

// MARK: - Device enumeration helpers

static std::vector<IDeckLink *> CopyAllDeckLinks() {
    std::vector<IDeckLink *> list;
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance();
    if (!iterator) return list;
    IDeckLink *deckLink = nullptr;
    while (iterator->Next(&deckLink) == S_OK && deckLink) {
        list.push_back(deckLink);   // +1 reference owned by the vector
        deckLink = nullptr;
    }
    iterator->Release();
    return list;
}

static NSString *IdentifierForDeckLink(IDeckLink *deckLink, NSUInteger index) {
    NSString *identifier = [NSString stringWithFormat:@"idx-%lu", (unsigned long)index];
    IDeckLinkProfileAttributes *attributes = nullptr;
    if (deckLink->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attributes) == S_OK && attributes) {
        int64_t persistentID = 0;
        if (attributes->GetInt(BMDDeckLinkPersistentID, &persistentID) == S_OK) {
            identifier = [NSString stringWithFormat:@"pid-%lld-%lu", (long long)persistentID, (unsigned long)index];
        }
        attributes->Release();
    }
    return identifier;
}

static NSString *NameForDeckLink(IDeckLink *deckLink) {
    CFStringRef name = nullptr;
    if (deckLink->GetDisplayName(&name) == S_OK && name) return TakeCFString(name);
    if (deckLink->GetModelName(&name) == S_OK && name) return TakeCFString(name);
    return @"DeckLink";
}

/// Returns a +1 reference to the device with the identifier, or nullptr.
static IDeckLink *CopyDeckLinkWithIdentifier(NSString *identifier) {
    IDeckLink *found = nullptr;
    std::vector<IDeckLink *> all = CopyAllDeckLinks();
    for (NSUInteger i = 0; i < all.size(); i++) {
        if (!found && [IdentifierForDeckLink(all[i], i) isEqualToString:identifier]) {
            found = all[i];
        } else {
            all[i]->Release();
        }
    }
    return found;
}

// MARK: - DLDeviceInfo

@interface DLDeviceInfo ()
@property (nonatomic, readwrite, copy) NSString *identifier;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite) BOOL supportsCapture;
@property (nonatomic, readwrite) BOOL supportsPlayback;
@property (nonatomic, readwrite) NSInteger maxAudioChannels;
@property (nonatomic, readwrite) BOOL supportsExternalKeying;
@end

@implementation DLDeviceInfo
- (NSString *)description { return [NSString stringWithFormat:@"%@ (%@)", self.name, self.identifier]; }
@end

// MARK: - DLVideoFormat

@interface DLVideoFormat ()
@property (nonatomic, readwrite) uint32_t displayMode;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite) NSInteger width;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite) int64_t frameDuration;
@property (nonatomic, readwrite) int64_t timeScale;
@end

@implementation DLVideoFormat
@end

static DLVideoFormat *FormatFromDisplayMode(IDeckLinkDisplayMode *mode) {
    DLVideoFormat *format = [DLVideoFormat new];
    CFStringRef name = nullptr;
    mode->GetName(&name);
    format.name = TakeCFString(name) ?: @"Unknown";
    format.displayMode = (uint32_t)mode->GetDisplayMode();
    format.width = mode->GetWidth();
    format.height = mode->GetHeight();
    BMDTimeValue duration = 0;
    BMDTimeScale scale = 0;
    mode->GetFrameRate(&duration, &scale);
    format.frameDuration = duration;
    format.timeScale = scale;
    return format;
}

// MARK: - DLDeckLink

@implementation DLDeckLink

+ (BOOL)isDriverInstalled {
    IDeckLinkAPIInformation *info = CreateDeckLinkAPIInformationInstance();
    if (!info) return NO;
    info->Release();
    return YES;
}

+ (NSString *)driverVersion {
    IDeckLinkAPIInformation *info = CreateDeckLinkAPIInformationInstance();
    if (!info) return nil;
    CFStringRef version = nullptr;
    NSString *result = nil;
    if (info->GetString(BMDDeckLinkAPIVersion, &version) == S_OK) result = TakeCFString(version);
    info->Release();
    return result;
}

+ (NSArray<DLDeviceInfo *> *)devices {
    NSMutableArray<DLDeviceInfo *> *result = [NSMutableArray array];
    std::vector<IDeckLink *> all = CopyAllDeckLinks();
    for (NSUInteger i = 0; i < all.size(); i++) {
        IDeckLink *deckLink = all[i];
        DLDeviceInfo *info = [DLDeviceInfo new];
        info.identifier = IdentifierForDeckLink(deckLink, i);
        info.name = NameForDeckLink(deckLink);
        IDeckLinkProfileAttributes *attributes = nullptr;
        if (deckLink->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attributes) == S_OK && attributes) {
            int64_t io = 0;
            if (attributes->GetInt(BMDDeckLinkVideoIOSupport, &io) == S_OK) {
                info.supportsCapture = (io & bmdDeviceSupportsCapture) != 0;
                info.supportsPlayback = (io & bmdDeviceSupportsPlayback) != 0;
            }
            int64_t channels = 0;
            if (attributes->GetInt(BMDDeckLinkMaximumAudioChannels, &channels) == S_OK) {
                info.maxAudioChannels = (NSInteger)channels;
            }
            bool externalKeying = false;
            if (attributes->GetFlag(BMDDeckLinkSupportsExternalKeying, &externalKeying) == S_OK) {
                info.supportsExternalKeying = externalKeying;
            }
            int64_t duplex = 0;
            if (attributes->GetInt(BMDDeckLinkDuplex, &duplex) == S_OK && duplex == bmdDuplexInactive) {
                info.supportsCapture = NO;
                info.supportsPlayback = NO;
            }
            attributes->Release();
        }
        [result addObject:info];
        deckLink->Release();
    }
    return result;
}

@end

// MARK: - Capture

@class DLCapture;

@interface DLCapture ()
- (void)handleFormatChange:(BMDVideoInputFormatChangedEvents)events
                      mode:(IDeckLinkDisplayMode *)mode
                     flags:(BMDDetectedVideoInputFormatFlags)flags;
- (void)handleFrame:(IDeckLinkVideoInputFrame *)frame audio:(IDeckLinkAudioInputPacket *)audio;
@property (nonatomic, readwrite, nullable) DLVideoFormat *currentFormat;
@property (nonatomic, readwrite, copy) NSString *deviceName;
@end

class CaptureCallback final : public IDeckLinkInputCallback {
public:
    explicit CaptureCallback(DLCapture *owner) : m_owner(owner), m_refCount(1) {}

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
        if (IIDEquals(iid, iunknown) || IIDEquals(iid, IID_IDeckLinkInputCallback)) {
            *ppv = static_cast<IDeckLinkInputCallback *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return ++m_refCount; }
    ULONG Release() override {
        ULONG value = --m_refCount;
        if (value == 0) delete this;
        return value;
    }
    HRESULT VideoInputFormatChanged(BMDVideoInputFormatChangedEvents events,
                                    IDeckLinkDisplayMode *mode,
                                    BMDDetectedVideoInputFormatFlags flags) override {
        DLCapture *owner = m_owner;
        if (owner && mode) [owner handleFormatChange:events mode:mode flags:flags];
        return S_OK;
    }
    HRESULT VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame, IDeckLinkAudioInputPacket *audio) override {
        @autoreleasepool {
            DLCapture *owner = m_owner;
            if (owner && frame) [owner handleFrame:frame audio:audio];
        }
        return S_OK;
    }

private:
    __weak DLCapture *m_owner;
    std::atomic<ULONG> m_refCount;
};

@implementation DLCapture {
    IDeckLink *_deckLink;
    IDeckLinkInput *_input;
    CaptureCallback *_callback;
    NSInteger _audioChannels;
    BOOL _running;
    BMDDisplayMode _activeMode;
}

- (instancetype)initWithDeviceIdentifier:(NSString *)identifier {
    self = [super init];
    if (!self) return nil;
    _deckLink = CopyDeckLinkWithIdentifier(identifier);
    if (!_deckLink) return nil;
    if (_deckLink->QueryInterface(IID_IDeckLinkInput, (void **)&_input) != S_OK || !_input) {
        _deckLink->Release();
        _deckLink = nullptr;
        return nil;
    }
    _deviceName = NameForDeckLink(_deckLink);
    _callback = new CaptureCallback(self);
    return self;
}

- (void)dealloc {
    [self stop];
    if (_input) { _input->SetCallback(nullptr); _input->Release(); }
    if (_callback) _callback->Release();
    if (_deckLink) _deckLink->Release();
}

- (BOOL)startWithAudioChannels:(NSInteger)audioChannels error:(NSError **)error {
    if (_running) return YES;
    _audioChannels = audioChannels;

    bool detection = false;
    IDeckLinkProfileAttributes *attributes = nullptr;
    if (_deckLink->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attributes) == S_OK && attributes) {
        attributes->GetFlag(BMDDeckLinkSupportsInputFormatDetection, &detection);
        attributes->Release();
    }

    BMDDisplayMode initialMode = bmdMode4K2160p2997;
    bool supported = false;
    if (_input->DoesSupportVideoMode(bmdVideoConnectionUnspecified, initialMode, bmdFormat10BitYUV,
                                     bmdNoVideoInputConversion, bmdSupportedVideoModeDefault,
                                     nullptr, &supported) != S_OK || !supported) {
        initialMode = bmdModeHD1080p2997;
    }

    _input->SetCallback(_callback);

    HRESULT hr = _input->EnableVideoInput(initialMode, bmdFormat10BitYUV,
                                          detection ? bmdVideoInputEnableFormatDetection : bmdVideoInputFlagDefault);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not enable video input. Is another app using this device?", hr);
        _input->SetCallback(nullptr);
        return NO;
    }
    hr = _input->EnableAudioInput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger, (uint32_t)audioChannels);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not enable audio input.", hr);
        _input->DisableVideoInput();
        _input->SetCallback(nullptr);
        return NO;
    }

    IDeckLinkDisplayMode *mode = nullptr;
    if (_input->GetDisplayMode(initialMode, &mode) == S_OK && mode) {
        self.currentFormat = FormatFromDisplayMode(mode);
        mode->Release();
    }
    _activeMode = initialMode;

    hr = _input->StartStreams();
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not start capture streams.", hr);
        _input->DisableAudioInput();
        _input->DisableVideoInput();
        _input->SetCallback(nullptr);
        return NO;
    }
    _running = YES;
    if (!detection) {
        id<DLCaptureDelegate> delegate = self.delegate;
        [delegate captureDidReportError:@"This device can't auto-detect the input format; assuming 2160p29.97."];
    }
    DLVideoFormat *format = self.currentFormat;
    if (format) [self.delegate captureDidChangeFormat:format];
    return YES;
}

- (void)stop {
    if (!_running) return;
    _running = NO;
    _input->StopStreams();
    _input->DisableVideoInput();
    _input->DisableAudioInput();
    _input->SetCallback(nullptr);
}

- (void)handleFormatChange:(BMDVideoInputFormatChangedEvents)events
                      mode:(IDeckLinkDisplayMode *)mode
                     flags:(BMDDetectedVideoInputFormatFlags)flags {
    (void)flags;
    BMDDisplayMode newMode = mode->GetDisplayMode();
    if ((events & bmdVideoInputDisplayModeChanged) && newMode != _activeMode) {
        _input->PauseStreams();
        _input->EnableVideoInput(newMode, bmdFormat10BitYUV, bmdVideoInputEnableFormatDetection);
        _input->FlushStreams();
        _input->StartStreams();
        _activeMode = newMode;
    }
    DLVideoFormat *format = FormatFromDisplayMode(mode);
    self.currentFormat = format;
    [self.delegate captureDidChangeFormat:format];
}

- (void)handleFrame:(IDeckLinkVideoInputFrame *)frame audio:(IDeckLinkAudioInputPacket *)audio {
    id<DLCaptureDelegate> delegate = self.delegate;
    if (!delegate) return;

    BOOL hasSignal = (frame->GetFlags() & bmdFrameHasNoInputSource) == 0;

    CVPixelBufferRef pixelBuffer = NULL;
    IDeckLinkMacVideoBuffer *macBuffer = nullptr;
    if (frame->QueryInterface(IID_IDeckLinkMacVideoBuffer, (void **)&macBuffer) == S_OK && macBuffer) {
        macBuffer->CreateCVPixelBufferRef((void **)&pixelBuffer);
        macBuffer->Release();
    }
    if (!pixelBuffer) return;

    NSString *timecode = nil;
    if (hasSignal) {
        IDeckLinkTimecode *tc = nullptr;
        if (frame->GetTimecode(bmdTimecodeRP188Any, &tc) == S_OK && tc) {
            CFStringRef tcString = nullptr;
            if (tc->GetString(&tcString) == S_OK) timecode = TakeCFString(tcString);
            tc->Release();
        }
    }

    const int32_t *samples = nullptr;
    long sampleFrames = 0;
    if (audio) {
        void *bytes = nullptr;
        if (audio->GetBytes(&bytes) == S_OK && bytes) {
            samples = (const int32_t *)bytes;
            sampleFrames = audio->GetSampleFrameCount();
        }
    }

    [delegate captureDidReceiveFrame:pixelBuffer
                           hasSignal:hasSignal
                            timecode:timecode
                               audio:samples
                   audioSampleFrames:sampleFrames
                       audioChannels:_audioChannels];
    CVPixelBufferRelease(pixelBuffer);
}

@end

// MARK: - Playout

@interface DLPlayout ()
- (void)handleCompletion:(BMDOutputFrameCompletionResult)result;
@property (nonatomic, readwrite, copy) NSString *deviceName;
@end

class PlayoutCallback final : public IDeckLinkVideoOutputCallback {
public:
    explicit PlayoutCallback(DLPlayout *owner) : m_owner(owner), m_refCount(1) {}

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
        if (IIDEquals(iid, iunknown) || IIDEquals(iid, IID_IDeckLinkVideoOutputCallback)) {
            *ppv = static_cast<IDeckLinkVideoOutputCallback *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return ++m_refCount; }
    ULONG Release() override {
        ULONG value = --m_refCount;
        if (value == 0) delete this;
        return value;
    }
    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame *completedFrame, BMDOutputFrameCompletionResult result) override {
        (void)completedFrame;
        @autoreleasepool {
            DLPlayout *owner = m_owner;
            if (owner) [owner handleCompletion:result];
        }
        return S_OK;
    }
    HRESULT ScheduledPlaybackHasStopped() override { return S_OK; }

private:
    __weak DLPlayout *m_owner;
    std::atomic<ULONG> m_refCount;
};

@implementation DLPlayout {
    IDeckLink *_deckLink;
    IDeckLinkOutput *_output;
    IDeckLinkMacOutput *_macOutput;
    PlayoutCallback *_callback;
    std::mutex _mutex;
    BMDTimeValue _nextFrameIndex;
    BMDTimeValue _nextAudioSample;
    BOOL _enabled;
    BOOL _audioEnabled;
    IDeckLinkKeyer *_keyer;
    std::atomic<bool> _running;
    int64_t _frameDuration;
    int64_t _timeScale;
    uint32_t _activeDisplayMode;
    NSInteger _frameWidth;
    NSInteger _frameHeight;
}

- (instancetype)initWithDeviceIdentifier:(NSString *)identifier {
    self = [super init];
    if (!self) return nil;
    _deckLink = CopyDeckLinkWithIdentifier(identifier);
    if (!_deckLink) return nil;
    if (_deckLink->QueryInterface(IID_IDeckLinkOutput, (void **)&_output) != S_OK || !_output) {
        _deckLink->Release();
        _deckLink = nullptr;
        return nil;
    }
    if (_output->QueryInterface(IID_IDeckLinkMacOutput, (void **)&_macOutput) != S_OK || !_macOutput) {
        _output->Release();
        _deckLink->Release();
        _output = nullptr;
        _deckLink = nullptr;
        return nil;
    }
    _deviceName = NameForDeckLink(_deckLink);
    _callback = new PlayoutCallback(self);
    _running = false;
    return self;
}

- (void)dealloc {
    [self stop];
    if (_macOutput) _macOutput->Release();
    if (_output) _output->Release();
    if (_callback) _callback->Release();
    if (_deckLink) _deckLink->Release();
}

- (int64_t)frameDuration { return _frameDuration; }
- (uint32_t)activeDisplayMode { return _activeDisplayMode; }
- (NSInteger)frameWidth { return _frameWidth; }
- (NSInteger)frameHeight { return _frameHeight; }
- (int64_t)timeScale { return _timeScale; }
- (BOOL)isRunning { return _running.load(); }

- (uint32_t)bufferedFrameCount {
    uint32_t count = 0;
    if (_output) _output->GetBufferedVideoFrameCount(&count);
    return count;
}

- (BOOL)enableWithDisplayMode:(uint32_t)displayMode audioChannels:(NSInteger)audioChannels error:(NSError **)error {
    std::lock_guard<std::mutex> lock(_mutex);
    IDeckLinkDisplayMode *mode = nullptr;
    if (_output->GetDisplayMode((BMDDisplayMode)displayMode, &mode) != S_OK || !mode) {
        if (error) *error = DLError(@"The output device doesn't support the recording's video format.", E_FAIL);
        return NO;
    }
    BMDTimeValue duration = 0;
    BMDTimeScale scale = 0;
    mode->GetFrameRate(&duration, &scale);
    _frameWidth = mode->GetWidth();
    _frameHeight = mode->GetHeight();
    mode->Release();
    _frameDuration = duration;
    _timeScale = scale;
    _activeDisplayMode = displayMode;

    bool supported = false;
    if (_output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, (BMDDisplayMode)displayMode, bmdFormat10BitYUV,
                                      bmdNoVideoOutputConversion, bmdSupportedVideoModeDefault,
                                      nullptr, &supported) != S_OK || !supported) {
        if (error) *error = DLError(@"The output device can't play this video format in 10-bit YUV.", E_FAIL);
        return NO;
    }

    HRESULT hr = _output->EnableVideoOutput((BMDDisplayMode)displayMode, bmdVideoOutputFlagDefault);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not enable video output. Is another app using this device?", hr);
        return NO;
    }
    hr = _output->EnableAudioOutput(bmdAudioSampleRate48kHz, bmdAudioSampleType32bitInteger,
                                    (uint32_t)audioChannels, bmdAudioOutputStreamTimestamped);
    if (hr != S_OK) {
        _output->DisableVideoOutput();
        if (error) *error = DLError(@"Could not enable audio output.", hr);
        return NO;
    }
    _output->SetScheduledFrameCompletionCallback(_callback);
    _output->BeginAudioPreroll();
    _nextFrameIndex = 0;
    _nextAudioSample = 0;
    _audioEnabled = YES;
    _enabled = YES;
    return YES;
}

- (BOOL)enableExternalKeyWithDisplayModes:(NSArray<NSNumber *> *)displayModes error:(NSError **)error {
    std::lock_guard<std::mutex> lock(_mutex);
    BMDDisplayMode chosen = bmdModeUnknown;
    for (NSNumber *candidate in displayModes) {
        bool supported = false;
        if (_output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, (BMDDisplayMode)candidate.unsignedIntValue,
                                          bmdFormat8BitBGRA, bmdNoVideoOutputConversion,
                                          bmdSupportedVideoModeKeying, nullptr, &supported) == S_OK && supported) {
            chosen = (BMDDisplayMode)candidate.unsignedIntValue;
            break;
        }
    }
    if (chosen == bmdModeUnknown) {
        if (error) *error = DLError(@"This device can't output key + fill in the recording's frame rate.", E_FAIL);
        return NO;
    }
    IDeckLinkDisplayMode *mode = nullptr;
    if (_output->GetDisplayMode(chosen, &mode) != S_OK || !mode) {
        if (error) *error = DLError(@"Couldn't read the key output's video mode.", E_FAIL);
        return NO;
    }
    BMDTimeValue duration = 0;
    BMDTimeScale scale = 0;
    mode->GetFrameRate(&duration, &scale);
    _frameWidth = mode->GetWidth();
    _frameHeight = mode->GetHeight();
    mode->Release();
    _frameDuration = duration;
    _timeScale = scale;
    _activeDisplayMode = (uint32_t)chosen;

    HRESULT hr = _output->EnableVideoOutput(chosen, bmdVideoOutputFlagDefault);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not enable the key output. Is another app using this device?", hr);
        return NO;
    }
    if (_deckLink->QueryInterface(IID_IDeckLinkKeyer, (void **)&_keyer) != S_OK || !_keyer) {
        _output->DisableVideoOutput();
        if (error) *error = DLError(@"This device doesn't support keying.", E_NOINTERFACE);
        return NO;
    }
    hr = _keyer->Enable(true);   // external: fill and key on separate connectors
    if (hr != S_OK) {
        _keyer->Release();
        _keyer = nullptr;
        _output->DisableVideoOutput();
        if (error) *error = DLError(@"Couldn't turn on external keying. In Blackmagic Desktop Video Setup, choose a profile that pairs a fill and key output.", hr);
        return NO;
    }
    _keyer->SetLevel(255);
    _output->SetScheduledFrameCompletionCallback(_callback);
    _nextFrameIndex = 0;
    _nextAudioSample = 0;
    _audioEnabled = NO;
    _enabled = YES;
    return YES;
}

- (BOOL)scheduleFrame:(CVPixelBufferRef)pixelBuffer
                audio:(const int32_t *)audio
    audioSampleFrames:(NSInteger)audioSampleFrames {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_enabled) return NO;

    IDeckLinkMutableVideoFrame *frame = nullptr;
    if (_macOutput->CreateVideoFrameFromCVPixelBufferRef(pixelBuffer, &frame) != S_OK || !frame) return NO;
    HRESULT hr = _output->ScheduleVideoFrame(frame, _nextFrameIndex * _frameDuration, _frameDuration, _timeScale);
    frame->Release();
    if (hr != S_OK) return NO;
    _nextFrameIndex++;

    if (_audioEnabled && audio && audioSampleFrames > 0) {
        uint32_t written = 0;
        _output->ScheduleAudioSamples((void *)audio, (uint32_t)audioSampleFrames, _nextAudioSample,
                                      bmdAudioSampleRate48kHz, &written);
    }
    _nextAudioSample += audioSampleFrames;
    return YES;
}

- (BOOL)startPlayback:(NSError **)error {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_enabled) {
        if (error) *error = DLError(@"Output is not enabled.", E_FAIL);
        return NO;
    }
    if (_audioEnabled) _output->EndAudioPreroll();
    HRESULT hr = _output->StartScheduledPlayback(0, _timeScale, 1.0);
    if (hr != S_OK) {
        if (error) *error = DLError(@"Could not start playback on the output device.", hr);
        return NO;
    }
    _running = true;
    return YES;
}

- (void)handleCompletion:(BMDOutputFrameCompletionResult)result {
    if (result == bmdOutputFrameFlushed || !_running.load()) return;
    id<DLPlayoutDelegate> delegate = self.delegate;
    [delegate playoutFrameCompleted:self
                               late:(result == bmdOutputFrameDisplayedLate)
                            dropped:(result == bmdOutputFrameDropped)];
}

- (void)stop {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_enabled) return;
    _running = false;
    BMDTimeValue actualStop = 0;
    _output->StopScheduledPlayback(0, &actualStop, _timeScale > 0 ? _timeScale : 1);
    _output->SetScheduledFrameCompletionCallback(nullptr);
    if (_keyer) {
        _keyer->Disable();
        _keyer->Release();
        _keyer = nullptr;
    }
    if (_audioEnabled) _output->DisableAudioOutput();
    _output->DisableVideoOutput();
    _audioEnabled = NO;
    _enabled = NO;
}

@end
