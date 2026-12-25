// The card under Glide, seen from the drawing programs: see glide_card.cpp
#ifndef GLIDE_CARD_H
#define GLIDE_CARD_H
#include <cstdint>
#include <type_traits>
// Megabytes of frame buffer, texture units
void card_open(int frame, int units);
// Notes a comparison of a buffer: 0 front, 1 back, 2 depth
void card_check(int which);
void card_retrace();
void card_store(const char *name);
extern "C" void voodoo_set(volatile void *to, const void *value, int size);
extern "C" void voodoo_get(const volatile void *from, void *value, int size);
// What a program does through the pointer of grLfbLock
template <class T> void put(T *to, std::type_identity_t<T> value) { voodoo_set(to, &value, sizeof(T)); }
template <class T> T take(const T *from) { T value; voodoo_get(from, &value, sizeof(T)); return value; }
#endif
