#include "shell/common/command_line_util_win.h"

int main() {
    return electron::AddQuoteForArg(L"two words") == L"\"two words\"" ? 0 : 1;
}
