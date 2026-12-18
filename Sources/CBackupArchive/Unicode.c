#include "CBackupArchive.h"
#include <unicode/uchar.h>
#include <unicode/ustring.h>

int32_t macha_casefold(const uint16_t *input, int32_t input_size, uint16_t *output, int32_t output_size) {
    UErrorCode status = U_ZERO_ERROR;
    int32_t size = u_strFoldCase(output, output_size, input, input_size, 0, &status);
    if (status == U_BUFFER_OVERFLOW_ERROR) return size;
    return U_FAILURE(status) ? -1 : size;
}

uint8_t macha_combining_class(uint32_t scalar) {
    return u_getCombiningClass((UChar32)scalar);
}
