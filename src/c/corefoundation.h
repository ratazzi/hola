// translate-c cannot handle the mach_msg descriptor types pulled in by the
// CoreFoundation umbrella header (via CFRunLoop/CFMachPort), and the eager
// _Static_asserts in mach/message.h fail under it. Nothing here needs mach
// messaging, so skip that header and include only what the codebase uses.
#define _MACH_MESSAGE_H_ 1
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFData.h>
#include <CoreFoundation/CFDate.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFPreferences.h>
#include <CoreFoundation/CFPropertyList.h>
#include <CoreFoundation/CFURL.h>
#include <CoreFoundation/CFURLAccess.h>
#include <CoreFoundation/CFError.h>
