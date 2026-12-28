#import "app.h"
#import <ImageIO/ImageIO.h>

#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "debug.h"
#include "wayland.h"

#define CLIPBOARD_MAX_PIXELS (64ULL * 1024ULL * 1024ULL)
#define CLIPBOARD_MAX_IMAGE_BYTES (15U * 1024U * 1024U)

/*
 * The clipboard is the general pasteboard (or $SHOE_PASTEBOARD, for
 * tests so they don't touch the user's clipboard). Files (e.g. copied
 * in Finder) are pasted as their paths, like dropped files.
 */

NSPasteboard *
clipboard_pasteboard(void)
{
    const char *name = getenv("SHOE_PASTEBOARD");
    if (name != NULL && name[0] != '\0') {
        NSString *ns = [NSString stringWithUTF8String:name];
        if (ns != nil)
            return [NSPasteboard pasteboardWithName:ns];
    }
    return [NSPasteboard generalPasteboard];
}

/*
 * Decodes UTF-8 strictly; if any byte sequence is invalid (RFC 3629:
 * overlong encodings, UTF-16 surrogates, > U+10FFFF, truncated or lone
 * continuation bytes), replaces invalid bytes with U+FFFD so OSC 52
 * and `shoe @ copy` don't silently drop the whole copy.
 */
static NSString *
utf8_string_lossy(const char *bytes, size_t len)
{
    if (len == 0)
        return @"";

    NSString *str = [[NSString alloc] initWithBytes:bytes
                                             length:len
                                           encoding:NSUTF8StringEncoding];
    if (str != nil)
        return str;

    NSMutableData *clean = [NSMutableData dataWithCapacity:len];
    const uint8_t *s = (const uint8_t *)bytes;
    static const uint8_t repl[3] = {0xEF, 0xBF, 0xBD};

    for (size_t i = 0; i < len;) {
        const uint8_t b0 = s[i];
        if (b0 < 0x80) {
            [clean appendBytes:&b0 length:1];
            i += 1;
            continue;
        }
        if (b0 >= 0xC2 && b0 <= 0xDF && i + 1 < len) {
            const uint8_t b1 = s[i + 1];
            if ((b1 & 0xC0) == 0x80) {
                [clean appendBytes:s + i length:2];
                i += 2;
                continue;
            }
        } else if (b0 >= 0xE0 && b0 <= 0xEF && i + 2 < len) {
            const uint8_t b1 = s[i + 1];
            const uint8_t b2 = s[i + 2];
            const bool valid_b1 =
                (b0 == 0xE0 && b1 >= 0xA0 && b1 <= 0xBF) ||
                (b0 == 0xED && b1 >= 0x80 && b1 <= 0x9F) ||
                (b0 != 0xE0 && b0 != 0xED && (b1 & 0xC0) == 0x80);
            if (valid_b1 && (b2 & 0xC0) == 0x80) {
                [clean appendBytes:s + i length:3];
                i += 3;
                continue;
            }
        } else if (b0 >= 0xF0 && b0 <= 0xF4 && i + 3 < len) {
            const uint8_t b1 = s[i + 1];
            const uint8_t b2 = s[i + 2];
            const uint8_t b3 = s[i + 3];
            const bool valid_b1 =
                (b0 == 0xF0 && b1 >= 0x90 && b1 <= 0xBF) ||
                (b0 == 0xF4 && b1 >= 0x80 && b1 <= 0x8F) ||
                (b0 >= 0xF1 && b0 <= 0xF3 && (b1 & 0xC0) == 0x80);
            if (valid_b1 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80) {
                [clean appendBytes:s + i length:4];
                i += 4;
                continue;
            }
        }
        [clean appendBytes:repl length:sizeof(repl)];
        i += 1;
    }

    NSString *result = [[NSString alloc] initWithData:clean encoding:NSUTF8StringEncoding];
    return result != nil ? result : @"";
}

static NSString *
normalize_mime(const char *mime_type)
{
    if (mime_type == NULL || mime_type[0] == '\0')
        return nil;

    NSString *raw = [NSString stringWithUTF8String:mime_type];
    if (raw == nil)
        return nil;

    const NSRange semi = [raw rangeOfString:@";"];
    if (semi.location != NSNotFound)
        raw = [raw substringToIndex:semi.location];

    raw = [[raw stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    return raw.length > 0 ? raw : nil;
}

static NSString *
detect_mime(const uint8_t *bytes, size_t len)
{
    static const uint8_t png_magic[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    if (len >= sizeof(png_magic) && memcmp(bytes, png_magic, sizeof(png_magic)) == 0)
        return @"image/png";
    if (len >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF)
        return @"image/jpeg";
    if (len >= 4 &&
        ((bytes[0] == 'I' && bytes[1] == 'I' && bytes[2] == '*' && bytes[3] == 0) ||
         (bytes[0] == 'M' && bytes[1] == 'M' && bytes[2] == 0 && bytes[3] == '*')))
    {
        return @"image/tiff";
    }
    return @"text/plain";
}

void
clipboard_clear(void)
{
    [clipboard_pasteboard() clearContents];
}

bool
clipboard_set_data(const void *data, size_t len, const char *mime_type, NSString **error)
{
    NSString *mime = normalize_mime(mime_type);
    if (mime == nil)
        mime = detect_mime((const uint8_t *)data, len);

    NSPasteboard *pb = clipboard_pasteboard();

    if ([mime isEqualToString:@"text/plain"]) {
        NSString *str = utf8_string_lossy((const char *)data, len);
        [pb clearContents];
        if (![pb setString:str forType:NSPasteboardTypeString]) {
            if (error != NULL)
                *error = @"failed to write text to clipboard";
            return false;
        }
        return true;
    }

    if ([mime isEqualToString:@"text/html"]) {
        NSString *str = utf8_string_lossy((const char *)data, len);
        [pb clearContents];
        if (![pb setString:str forType:NSPasteboardTypeHTML]) {
            if (error != NULL)
                *error = @"failed to write HTML to clipboard";
            return false;
        }
        return true;
    }

    NSPasteboardType pbType = nil;
    if ([mime isEqualToString:@"image/png"])
        pbType = NSPasteboardTypePNG;
    else if ([mime isEqualToString:@"image/tiff"])
        pbType = NSPasteboardTypeTIFF;
    else if ([mime isEqualToString:@"image/jpeg"] || [mime isEqualToString:@"image/jpg"])
        pbType = @"public.jpeg";

    if (pbType == nil) {
        if (error != NULL) {
            *error = [NSString stringWithFormat:@"unsupported MIME type: %@", mime];
        }
        return false;
    }

    NSData *payload = len > 0 ? [NSData dataWithBytes:data length:len] : [NSData data];
    [pb clearContents];
    if (![pb setData:payload forType:pbType]) {
        if (error != NULL)
            *error = [NSString stringWithFormat:@"failed to write %@ to clipboard", mime];
        return false;
    }
    return true;
}

static bool
image_within_limits(NSData *raw, NSString **error)
{
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)raw, NULL);
    if (src == NULL) {
        if (error != NULL)
            *error = @"clipboard image could not be inspected";
        return false;
    }

    bool ok = false;
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    if (props != NULL) {
        NSNumber *w = [(__bridge NSDictionary *)props objectForKey:(__bridge NSString *)kCGImagePropertyPixelWidth];
        NSNumber *h = [(__bridge NSDictionary *)props objectForKey:(__bridge NSString *)kCGImagePropertyPixelHeight];
        const unsigned long long width = w != nil && w.longLongValue > 0 ? (unsigned long long)w.longLongValue : 0;
        const unsigned long long height = h != nil && h.longLongValue > 0 ? (unsigned long long)h.longLongValue : 0;
        if (width > 0 && height > 0 && width <= CLIPBOARD_MAX_PIXELS / height) {
            ok = true;
        } else if (error != NULL) {
            *error = @"clipboard image dimensions exceed limit (64 megapixels)";
        }
        CFRelease(props);
    } else if (error != NULL) {
        *error = @"clipboard image has no dimensions";
    }

    CFRelease(src);
    return ok;
}

static NSData *
convert_image_data(NSPasteboard *pb, NSArray<NSPasteboardType> *sources,
                   NSBitmapImageFileType fileType, NSString **error)
{
    for (NSPasteboardType type in sources) {
        NSData *raw = [pb dataForType:type];
        if (raw == nil)
            continue;
        if (!image_within_limits(raw, error))
            return nil;
        NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:raw];
        NSData *out = rep != nil ? [rep representationUsingType:fileType properties:@{}] : nil;
        if (out != nil) {
            if (out.length > CLIPBOARD_MAX_IMAGE_BYTES) {
                if (error != NULL)
                    *error = @"converted image is too large (15 MB at most)";
                return nil;
            }
            return out;
        }
    }
    if (error != NULL && *error == nil)
        *error = @"clipboard has no image";
    return nil;
}

NSData *
clipboard_get_data(const char *mime_type, NSString **error)
{
    NSString *mime = normalize_mime(mime_type);
    if (mime == nil)
        mime = @"text/plain";

    NSPasteboard *pb = clipboard_pasteboard();

    if ([mime isEqualToString:@"text/plain"]) {
        NSString *str = [pb stringForType:NSPasteboardTypeString];
        if (str == nil) {
            if (pb.types.count > 0) {
                if (error != NULL)
                    *error = @"clipboard has no text/plain";
                return nil;
            }
            return [NSData data];
        }
        NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
        return data != nil ? data : [NSData data];
    }

    if ([mime isEqualToString:@"text/html"]) {
        NSData *data = [pb dataForType:NSPasteboardTypeHTML];
        if (data == nil) {
            if (error != NULL)
                *error = @"clipboard has no text/html";
            return nil;
        }
        return data;
    }

    if ([mime isEqualToString:@"image/png"]) {
        NSData *data = [pb dataForType:NSPasteboardTypePNG];
        if (data != nil)
            return data;
        return convert_image_data(pb, @[NSPasteboardTypeTIFF, @"public.jpeg"],
                                  NSBitmapImageFileTypePNG, error);
    }

    if ([mime isEqualToString:@"image/tiff"]) {
        NSData *data = [pb dataForType:NSPasteboardTypeTIFF];
        if (data != nil)
            return data;
        return convert_image_data(pb, @[NSPasteboardTypePNG, @"public.jpeg"],
                                  NSBitmapImageFileTypeTIFF, error);
    }

    if ([mime isEqualToString:@"image/jpeg"] || [mime isEqualToString:@"image/jpg"]) {
        NSData *data = [pb dataForType:@"public.jpeg"];
        if (data != nil)
            return data;
        return convert_image_data(pb, @[NSPasteboardTypePNG, NSPasteboardTypeTIFF],
                                  NSBitmapImageFileTypeJPEG, error);
    }

    if (error != NULL)
        *error = [NSString stringWithFormat:@"unsupported MIME type: %@", mime];
    return nil;
}

long
wayl_clipboard_set(struct wayland *wayl, const char *text)
{
    NSString *str = utf8_string_lossy(text, strlen(text));
    if (str == nil)
        return -1;

    NSPasteboard *pb = clipboard_pasteboard();
    [pb clearContents];

    if (![pb setString:str forType:NSPasteboardTypeString])
        return -1;

    return pb.changeCount;
}

void
wayl_clipboard_clear(struct wayland *wayl, long change_count)
{
    NSPasteboard *pb = clipboard_pasteboard();

    /* Only if it still holds what we put there */
    if (pb.changeCount == change_count)
        [pb clearContents];
}

NSArray<NSURL *> *
clipboard_file_urls(NSPasteboard *pb)
{
    NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                               options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];

    /*
     * The Finder gives files by reference (file:///.file/id=...), which
     * is nothing a shell could use: the files' paths
     */
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSURL *file = url.filePathURL;
        if (file != nil)
            [files addObject:file];
    }
    return files;
}

bool
wayl_clipboard_has_data(const struct wayland *wayl)
{
    NSPasteboard *pb = clipboard_pasteboard();
    return [pb availableTypeFromArray:@[NSPasteboardTypeString, NSPasteboardTypeFileURL]] != nil;
}

char *
wayl_clipboard_get(struct wayland *wayl, enum data_offer_mime_type *mime_type,
                   size_t *len)
{
    NSPasteboard *pb = clipboard_pasteboard();
    NSString *text = nil;

    NSArray<NSURL *> *urls = clipboard_file_urls(pb);
    if (urls.count > 0) {
        NSMutableString *list = [NSMutableString string];
        for (NSURL *url in urls)
            [list appendFormat:@"%@\r\n", url.absoluteString];

        text = list;
        *mime_type = DATA_OFFER_MIME_URI_LIST;
    } else {
        text = [pb stringForType:NSPasteboardTypeString];
        *mime_type = DATA_OFFER_MIME_TEXT_UTF8;
    }

    if (text == nil)
        return NULL;

    const char *utf8 = text.UTF8String;
    if (utf8 == NULL)
        return NULL;

    *len = strlen(utf8);
    return strdup(utf8);
}

UNITTEST
{
    @autoreleasepool {
        /* Valid ASCII, multibyte UTF-8, and emoji */
        xassert([utf8_string_lossy("hello", 5) isEqualToString:@"hello"]);
        const char emoji[] = "hi \xC3\xBC \xF0\x9F\x9A\x80";
        xassert([utf8_string_lossy(emoji, sizeof(emoji) - 1) isEqualToString:@"hi ü 🚀"]);

        /* Truncated multibyte sequence */
        const char trunc[] = {'a', (char)0xE2, (char)0x82};
        xassert([utf8_string_lossy(trunc, sizeof(trunc)) isEqualToString:@"a\uFFFD\uFFFD"]);

        /* Lone continuation byte */
        const char cont[] = {'x', (char)0x80, 'y'};
        xassert([utf8_string_lossy(cont, sizeof(cont)) isEqualToString:@"x\uFFFDy"]);

        /* Overlong 2-byte encoding (0xC0 0xAF) and UTF-16 surrogate (U+D800: 0xED 0xA0 0x80) */
        const char overlong[] = {(char)0xC0, (char)0xAF, 'z'};
        xassert([utf8_string_lossy(overlong, sizeof(overlong)) isEqualToString:@"\uFFFD\uFFFDz"]);
        const char surrogate[] = {(char)0xED, (char)0xA0, (char)0x80, '!'};
        xassert([utf8_string_lossy(surrogate, sizeof(surrogate)) isEqualToString:@"\uFFFD\uFFFD\uFFFD!"]);

        /* MIME detection & normalization */
        static const uint8_t png[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
        static const uint8_t jpg[3] = {0xFF, 0xD8, 0xFF};
        static const uint8_t tiff[4] = {'I', 'I', '*', 0};
        xassert([detect_mime(png, sizeof(png)) isEqualToString:@"image/png"]);
        xassert([detect_mime(jpg, sizeof(jpg)) isEqualToString:@"image/jpeg"]);
        xassert([detect_mime(tiff, sizeof(tiff)) isEqualToString:@"image/tiff"]);
        xassert([detect_mime((const uint8_t *)"hello", 5) isEqualToString:@"text/plain"]);
        xassert([normalize_mime("Text/Plain; charset=utf-8") isEqualToString:@"text/plain"]);
    }
}
