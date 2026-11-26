#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: type-to-pid <pid> <text>\n");
        return 1;
    }

    pid_t pid = (pid_t)atoi(argv[1]);
    CFStringRef string = CFStringCreateWithCString(NULL, argv[2], kCFStringEncodingUTF8);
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
        CGEventPostToPid(pid, down);
        CFRelease(down);

        CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
        CGEventKeyboardSetUnicodeString(up, 1, &character);
        CGEventPostToPid(pid, up);
        CFRelease(up);
    }

    free(buffer);
    CFRelease(string);
    printf("typed %ld characters to pid %d\n", (long)length, pid);
    return 0;
}
