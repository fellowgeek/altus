package cloud.altus.android;

import android.graphics.Bitmap;
import android.graphics.ImageDecoder;
import android.util.Size;
import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.ByteBuffer;
import okhttp3.Response;
import okhttp3.ResponseBody;
import okio.BufferedSource;

final class Mp3Cover {
    // Match the server's limits for ID3 tags and embedded pictures.
    private static final int MAX_BYTES = 8 * 1024 * 1024;
    private static final int MAX_PIXELS = 16_000_000;
    private static final int THUMB_SIZE = 320;

    static Bitmap fromThumbnail(Response response) throws IOException {
        ResponseBody body = response.body();
        // Older servers can return the audio stream for a thumbnail request.
        if (response.code() != 200 || body == null || body.contentType() == null
                || !"image".equals(body.contentType().type()) || body.contentLength() > MAX_BYTES) return null;
        BufferedSource source = body.source();
        if (source.request(MAX_BYTES + 1L)) return null;
        byte[] bytes = source.readByteArray();
        return decode(bytes, 0, bytes.length);
    }

    static Bitmap fromFile(File file) throws IOException {
        byte[] header = new byte[10];
        byte[] tag;
        try (RandomAccessFile input = new RandomAccessFile(file, "r")) {
            if (input.length() < header.length) return null;
            input.readFully(header);
            if (header[0] != 'I' || header[1] != 'D' || header[2] != '3') return null;
            if (header[3] < 2 || header[3] > 4 || (header[3] == 2 && (header[5] & 0x40) != 0)) return null;
            int size = readSize(header, 6, 4, 7);
            if (size <= 0 || size > MAX_BYTES || size > input.length() - header.length) return null;
            tag = new byte[size];
            input.readFully(tag);
        }
        return findPicture(tag, header[3], header[5]);
    }

    // ID3v2.2 uses PIC frames and v2.3/v2.4 use APIC. Android's
    // MediaMetadataRetriever can return any picture, including the back cover.
    private static Bitmap findPicture(byte[] tag, int version, int flags) {
        int end = tag.length;
        boolean unsynchronized = (flags & 0x80) != 0;
        if (version < 4 && unsynchronized) end = removeUnsynchronization(tag, 0, end);
        int offset = 0;
        if ((flags & 0x40) != 0) {
            if (end < 4) return null;
            offset = version == 4 ? readSize(tag, 0, 4, 7) : 4 + readSize(tag, 0, 4, 8);
            if (offset < 6 || offset > end) return null;
        }
        Bitmap fallback = null;
        int headerSize = version == 2 ? 6 : 10;
        while (offset <= end - headerSize && tag[offset] != 0) {
            int frame = offset;
            int length = version == 2 ? readSize(tag, frame + 3, 3, 8)
                    : readSize(tag, frame + 4, 4, version == 4 ? 7 : 8);
            int start = frame + headerSize;
            if (length <= 0 || length > end - start) break;
            offset = start + length;
            int id = version == 2 ? frame : frame + 1;
            if ((version != 2 && tag[frame] != 'A') || tag[id] != 'P' || tag[id + 1] != 'I' || tag[id + 2] != 'C') continue;
            int format = version == 2 ? 0 : tag[frame + 9] & 0xff;
            if ((version == 3 && format != 0) || (version == 4 && (format & ~3) != 0)) continue;

            int pictureEnd = offset;
            if (version == 4 && (unsynchronized || (format & 2) != 0))
                pictureEnd = removeUnsynchronization(tag, start, pictureEnd);
            if ((format & 1) != 0) start += 4; // Skip the v2.4 data length indicator.
            if (pictureEnd - start < 5) continue;
            int mimeEnd = start + 3;
            if (version != 2) {
                mimeEnd = start + 1;
                while (mimeEnd < pictureEnd && tag[mimeEnd] != 0) mimeEnd++;
            }
            if (mimeEnd + 2 >= pictureEnd) continue;
            boolean front = tag[mimeEnd + 1] == 3;
            if (!front && fallback != null) continue;
            int unit = tag[start] == 1 || tag[start] == 2 ? 2 : 1;
            int pos = mimeEnd + 2;
            while (pos <= pictureEnd - unit && (tag[pos] != 0 || (unit == 2 && tag[pos + 1] != 0))) pos += unit;
            pos += unit;
            if (pos >= pictureEnd) continue;
            Bitmap bitmap = decode(tag, pos, pictureEnd - pos);
            if (bitmap == null) continue;
            if (front) {
                if (fallback != null) fallback.recycle();
                return bitmap;
            }
            fallback = bitmap;
        }
        return fallback;
    }

    private static int readSize(byte[] bytes, int offset, int count, int bits) {
        int value = 0;
        for (int i = 0; i < count; i++) {
            int next = bytes[offset + i] & 0xff;
            if (bits == 7 && next >= 128) return -1;
            value = (value << bits) | next;
        }
        return value;
    }

    // ID3 unsynchronization inserts a zero after certain 0xff bytes.
    private static int removeUnsynchronization(byte[] bytes, int start, int end) {
        int write = start;
        for (int read = start; read < end; read++) {
            byte value = bytes[read];
            bytes[write++] = value;
            if (value == (byte) 0xff && read + 1 < end && bytes[read + 1] == 0) read++;
        }
        return write;
    }

    private static Bitmap decode(byte[] bytes, int offset, int length) {
        if (length == 0) return null;
        ImageDecoder.Source source = ImageDecoder.createSource(ByteBuffer.wrap(bytes, offset, length).slice());
        try {
            return ImageDecoder.decodeBitmap(source, (decoder, info, src) -> {
                Size size = info.getSize();
                String type = info.getMimeType();
                if (!("image/jpeg".equals(type) || "image/png".equals(type) || "image/gif".equals(type) || "image/webp".equals(type))
                        || (long) size.getWidth() * size.getHeight() > MAX_PIXELS)
                    throw new IllegalArgumentException("Unsupported cover image.");
                int longest = Math.max(size.getWidth(), size.getHeight());
                if (longest > THUMB_SIZE) {
                    float scale = (float) THUMB_SIZE / longest;
                    decoder.setTargetSize(Math.max(1, Math.round(size.getWidth() * scale)),
                            Math.max(1, Math.round(size.getHeight() * scale)));
                }
                decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
            });
        } catch (IOException | IllegalArgumentException e) { return null; }
    }
}
