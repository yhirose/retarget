#ifndef MicrophoneDriver_h
#define MicrophoneDriver_h

#include <CoreAudio/AudioServerPlugIn.h>

// The sender finds the two devices by these.
#define kRetargetMicrophoneUID "io.github.yhirose.retarget.microphone"
#define kRetargetFeedUID "io.github.yhirose.retarget.microphone.feed"
#define kRetargetMicrophoneRate 48000

/// The plug-in's factory, named in the driver's Info.plist.
void *_Nullable RetargetMicrophone_Create(CFAllocatorRef _Nullable allocator, CFUUIDRef _Nonnull type);

#endif
