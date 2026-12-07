#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// Prints the Shortcuts running API as the device has it: classes whose name
// starts with WF, their -init* methods, and any runSource-ish constants.
int main(int argc, char **argv) {
    @autoreleasepool {
        void *handle = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
                              RTLD_NOW);
        if (handle == NULL) {
            handle = dlopen("/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
                            RTLD_LAZY);
        }
        printf("WorkflowKit handle=%p err=%s\n", handle, dlerror() ?: "none");

        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        for (unsigned int index = 0; index < count; index++) {
            const char *name = class_getName(classes[index]);
            if (strncmp(name, "WF", 2) != 0) {
                continue;
            }
            if (strstr(name, "Runner") == NULL && strstr(name, "Reference") == NULL &&
                strstr(name, "Database") == NULL && strstr(name, "Shortcut") == NULL) {
                continue;
            }
            printf("CLASS %s\n", name);
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(object_getClass(classes[index]), &methodCount);
            for (unsigned int m = 0; m < methodCount; m++) {
                const char *sel = sel_getName(method_getName(methods[m]));
                if (strncmp(sel, "init", 4) == 0 || strstr(sel, "run") != NULL ||
                    strstr(sel, "Run") != NULL) {
                    printf("  +%s %s\n", sel, method_getTypeEncoding(methods[m]));
                }
            }
            free(methods);
            methods = class_copyMethodList(classes[index], &methodCount);
            for (unsigned int m = 0; m < methodCount; m++) {
                const char *sel = sel_getName(method_getName(methods[m]));
                if (strncmp(sel, "init", 4) == 0 || strstr(sel, "run") != NULL ||
                    strstr(sel, "Run") != NULL || strstr(sel, "start") != NULL) {
                    printf("  -%s %s\n", sel, method_getTypeEncoding(methods[m]));
                }
            }
            free(methods);
        }
        free(classes);
    }
    return 0;
}
