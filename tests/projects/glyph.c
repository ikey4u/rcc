#include <ft2build.h>
#include FT_FREETYPE_H
#include <stdio.h>

int main(int argc, char **argv) {
    FT_Library lib;
    FT_Face face;
    if (argc != 2 || FT_Init_FreeType(&lib) ||
        FT_New_Face(lib, argv[1], 0, &face) ||
        FT_Select_Size(face, 0) || !FT_Get_Char_Index(face, 'A') ||
        FT_Load_Char(face, 'A', FT_LOAD_RENDER))
        return 1;
    FT_Bitmap *bitmap = &face->glyph->bitmap;
    if (bitmap->width != 8 || bitmap->rows != 8 || bitmap->buffer[0] != 0x18)
        return 2;
    puts("glyph-A-ok");
    FT_Done_Face(face);
    FT_Done_FreeType(lib);
    return 0;
}
