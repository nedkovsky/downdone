#include <ApplicationServices/ApplicationServices.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: post-double-click-c <pid> <x> <y>\n");
        return 1;
    }

    pid_t pid = (pid_t)atoi(argv[1]);
    CGPoint point = CGPointMake(atof(argv[2]), atof(argv[3]));

    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
    if (!source) {
        fprintf(stderr, "cannot create event source\n");
        return 1;
    }

    CGEventRef moved = CGEventCreateMouseEvent(source, kCGEventMouseMoved, point, kCGMouseButtonLeft);
    CGEventPostToPid(pid, moved);
    CFRelease(moved);
    usleep(100000);

    CGEventRef down1 = CGEventCreateMouseEvent(source, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(down1, kCGMouseEventClickState, 1);
    CGEventPostToPid(pid, down1);
    CFRelease(down1);
    usleep(60000);

    CGEventRef up1 = CGEventCreateMouseEvent(source, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(up1, kCGMouseEventClickState, 1);
    CGEventPostToPid(pid, up1);
    CFRelease(up1);
    usleep(80000);

    CGEventRef down2 = CGEventCreateMouseEvent(source, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(down2, kCGMouseEventClickState, 2);
    CGEventPostToPid(pid, down2);
    CFRelease(down2);
    usleep(60000);

    CGEventRef up2 = CGEventCreateMouseEvent(source, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
    CGEventSetIntegerValueField(up2, kCGMouseEventClickState, 2);
    CGEventPostToPid(pid, up2);
    CFRelease(up2);

    CFRelease(source);
    printf("double-click posted to pid %d at (%.0f, %.0f)\n", pid, point.x, point.y);
    return 0;
}
