#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: type-global <text>\n");
        return 1;
    }

    CFStringRef string = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
    if (!string) {
        fprintf(stderr, "cannot create string\n");
        return 1;
    }

    CFIndex length = CFStringGetLength(string);
    UniChar *buffer = malloc(sizeof(UniChar) * (size_t)length);
    if (!buffer) {
        CFRelease(string);
        return 1;
    }
    CFStringGetCharacters(string, CFRangeMake(0, length), buffer);

    for (CFIndex index = 0; index < length; index++) {
        UniChar character = buffer[index];

        CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
        CGEventKeyboardSetUnicodeString(down, 1, &character);
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);

        CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
        CGEventKeyboardSetUnicodeString(up, 1, &character);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
        usleep(15000);
    }

    free(buffer);
    CFRelease(string);
    printf("typed %ld characters globally\n", (long)length);
    return 0;
}
