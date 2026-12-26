#include <Carbon/Carbon.h>
#include "LocalChannel.h"

// Регистрируются только четыре сочетания. События клавиатуры не прослушиваются.
static EventHotKeyRef keys[4];
static EventHandlerRef handler;
static void (*action)(int);
static const OSType signature = 0x53524c59;

static OSStatus pressed(EventHandlerCallRef next, EventRef event, void *unused) {
    EventHotKeyID id;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                          NULL, sizeof(id), NULL, &id) != noErr ||
        id.signature != signature || id.id >= 4 || !action) return eventNotHandledErr;
    action((int)id.id);
    return noErr;
}

int sv_hotkeys(int enabled, void (*callback)(int)) {
    action = NULL;
    for (int i = 0; i < 4; ++i) {
        if (keys[i]) UnregisterEventHotKey(keys[i]);
        keys[i] = NULL;
    }
    if (handler) RemoveEventHandler(handler);
    handler = NULL;
    if (!enabled) return 1;
    EventTypeSpec type = { kEventClassKeyboard, kEventHotKeyPressed };
    if (InstallApplicationEventHandler(pressed, 1, &type, NULL, &handler) != noErr) return 0;
    UInt32 codes[] = { kVK_ANSI_P, kVK_ANSI_N, kVK_ANSI_R, kVK_ANSI_S };
    for (UInt32 i = 0; i < 4; ++i) {
        EventHotKeyID id = { signature, i };
        if (RegisterEventHotKey(codes[i], controlKey | optionKey | cmdKey, id,
                                GetApplicationEventTarget(), 0, &keys[i]) != noErr) {
            sv_hotkeys(0, NULL);
            return 0;
        }
    }
    action = callback;
    return 1;
}
