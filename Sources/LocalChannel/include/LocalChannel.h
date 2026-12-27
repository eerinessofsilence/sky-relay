#pragma once
#include <readpassphrase.h>
static inline void sv_clear_input(volatile char *buffer, size_t count) {
    while (count) buffer[--count] = 0;
}

int sv_listen(const char *path);
int sv_accept(int listener);
int sv_connect(const char *path);
int sv_send(int fd, const void *bytes, int length);
int sv_receive(int fd, void *bytes, int capacity);
int sv_input(void *bytes, int capacity);
int sv_hotkeys(int enabled, void (*callback)(int));
int sv_connect_turn(const char *path);
int sv_accept_turn(int listener);
int sv_monitor_key(void);
void sv_monitor_interrupts(void);
