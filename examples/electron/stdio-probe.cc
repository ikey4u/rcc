#include "shell/app/uv_stdio_fix.h"

#include <sys/stat.h>
#include <unistd.h>

int main() {
    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; ++fd) {
        if (close(fd) != 0) {
            return 1;
        }
    }
    FixStdioStreams();
    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; ++fd) {
        struct stat status {};
        if (fstat(fd, &status) != 0 || !S_ISCHR(status.st_mode)) {
            return 1;
        }
    }
    return 0;
}
