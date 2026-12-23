//
//  WhispererIOS-Bridging-Header.h
//  WhispererIOS
//
//  whisper.cpp C API for the shared WhisperBridge. Unlike the macOS header this
//  does not pull in dns_sd.h or the Privacy Shield audio driver, which are Mac-only.
//

#ifndef WhispererIOS_Bridging_Header_h
#define WhispererIOS_Bridging_Header_h

#include "../whisper.cpp/ggml/include/ggml.h"
#include "../whisper.cpp/ggml/include/ggml-cpu.h"
#include "../whisper.cpp/ggml/include/ggml-backend.h"
#include "../whisper.cpp/include/whisper.h"

#import "../Whisperer/Core/ObjCExceptionCatcher.h"

#endif /* WhispererIOS_Bridging_Header_h */
