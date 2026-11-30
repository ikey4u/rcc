#include "third_party/pdfium/public/fpdfview.h"
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    FPDF_InitLibrary();
    FPDF_DOCUMENT doc = FPDF_LoadDocument(argv[1], NULL);
    if (!doc || FPDF_GetPageCount(doc) != 1) return 2;
    FPDF_PAGE page = FPDF_LoadPage(doc, 0);
    if (!page || FPDF_GetPageWidth(page) != 32 || FPDF_GetPageHeight(page) != 32) return 3;
    FPDF_BITMAP bitmap = FPDFBitmap_Create(32, 32, 0);
    if (!bitmap) return 4;
    FPDFBitmap_FillRect(bitmap, 0, 0, 32, 32, 0xffffffff);
    FPDF_RenderPageBitmap(bitmap, page, 0, 0, 32, 32, 0, 0);
    const unsigned char *pixels = FPDFBitmap_GetBuffer(bitmap);
    int stride = FPDFBitmap_GetStride(bitmap);
    const unsigned char *red = pixels + 16 * stride + 16 * 4;
    int ok = red[0] == 0 && red[1] == 0 && red[2] == 255 &&
             pixels[0] == 255 && pixels[1] == 255 && pixels[2] == 255;
    FPDFBitmap_Destroy(bitmap);
    FPDF_ClosePage(page);
    FPDF_CloseDocument(doc);
    FPDF_DestroyLibrary();
    if (!ok) return 5;
    puts("pdf-render-ok");
    return 0;
}
