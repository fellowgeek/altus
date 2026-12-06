package cloud.altus.android;

import android.graphics.Bitmap;
import android.graphics.Color;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import okhttp3.*;
import okio.Buffer;
import org.junit.*;
import org.junit.runner.RunWith;
import static org.junit.Assert.*;

@RunWith(AndroidJUnit4.class)
public class Mp3CoverTest {
    private File download;
    private byte[] front, back;

    @Before public void setup() throws Exception {
        File cache = InstrumentationRegistry.getInstrumentation().getTargetContext().getCacheDir();
        download = File.createTempFile("ready-", "", cache);
        front = png(Color.RED);
        back = png(Color.BLUE);
    }

    @After public void cleanup() { download.delete(); }

    private static byte[] png(int color) {
        Bitmap image = Bitmap.createBitmap(640, 320, Bitmap.Config.ARGB_8888);
        image.eraseColor(color);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        image.compress(Bitmap.CompressFormat.PNG, 100, out);
        image.recycle();
        return out.toByteArray();
    }

    private static byte[] size(int value, int width, int bits) {
        byte[] bytes = new byte[width];
        for (int i = width - 1; i >= 0; i--) {
            bytes[i] = (byte) (value & ((1 << bits) - 1));
            value >>>= bits;
        }
        return bytes;
    }

    private static byte[] join(byte[]... parts) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (byte[] part : parts) out.write(part, 0, part.length);
        return out.toByteArray();
    }

    private static byte[] frame(int version, int type, int flags, byte[] image) {
        boolean pic = version == 2;
        byte[] mime = (pic ? "PNG" : "image/png\0").getBytes(StandardCharsets.US_ASCII);
        // UTF-16LE description with a BOM and a two-byte terminator.
        byte[] payload = join(new byte[]{1}, mime, new byte[]{(byte) type, -1, -2, 'a', 0, 0, 0}, image);
        if ((flags & 1) != 0) payload = join(size(payload.length, 4, 7), payload);
        if ((flags & 2) != 0) {
            ByteArrayOutputStream escaped = new ByteArrayOutputStream();
            for (byte b : payload) {
                escaped.write(b);
                if (b == (byte) 0xff) escaped.write(0);
            }
            payload = escaped.toByteArray();
        }
        return join((pic ? "PIC" : "APIC").getBytes(StandardCharsets.US_ASCII),
                size(payload.length, pic ? 3 : 4, version == 4 ? 7 : 8),
                pic ? new byte[0] : new byte[]{0, (byte) flags}, payload);
    }

    private static byte[] tag(int version, int flags, byte[]... frames) {
        byte[] data = join(frames);
        return join(new byte[]{'I', 'D', '3', (byte) version, 0, (byte) flags}, size(data.length, 4, 7), data);
    }

    private Bitmap fromFile(byte[] bytes) throws Exception {
        Files.write(download.toPath(), bytes);
        return Mp3Cover.fromFile(download);
    }

    private static void assertCover(int color, Bitmap bitmap) {
        assertNotNull(bitmap);
        try {
            assertEquals(320, bitmap.getWidth());
            assertEquals(160, bitmap.getHeight());
            assertEquals(color, bitmap.getPixel(0, 0));
        } finally { bitmap.recycle(); }
    }

    @Test public void downloadedTagPrefersFrontAcrossId3Versions() throws Exception {
        for (int version = 2; version <= 4; version++) {
            assertCover(Color.RED, fromFile(tag(version, 0, frame(version, 4, 0, back), frame(version, 3, 0, front))));
        }
    }

    @Test public void handlesExtendedHeaderAndUnsynchronizedV24Picture() throws Exception {
        byte[] extended = {0, 0, 0, 6, 1, 0};
        assertCover(Color.RED, fromFile(tag(4, 0x40, extended, frame(4, 3, 3, front))));
    }

    @Test public void unrenderableFrontFallsBackToFirstUsablePicture() throws Exception {
        assertCover(Color.BLUE, fromFile(tag(3, 0, frame(3, 4, 0, back), frame(3, 3, 0, new byte[]{1, 2, 3}))));
    }

    @Test public void invalidMissingAndOversizedTagsHaveNoCover() throws Exception {
        assertNull(fromFile(new byte[100]));
        assertNull(fromFile(tag(3, 0, new byte[10])));
        byte[] truncated = tag(3, 0, frame(3, 3, 0, front));
        assertNull(fromFile(java.util.Arrays.copyOf(truncated, truncated.length - 1)));
        assertNull(fromFile(join(new byte[]{'I','D','3',3,0,0}, size(9 * 1024 * 1024, 4, 7))));
    }

    private static Response response(int code, String type, long length, Buffer body) {
        return new Response.Builder().request(new Request.Builder().url("https://fixture.invalid/thumb").build())
                .protocol(Protocol.HTTP_1_1).code(code).message("Fixture")
                .body(ResponseBody.create(MediaType.get(type), length, body)).build();
    }

    @Test public void acceptsChunkedImagesAndSkipsEmptyOrInvalidImages() throws Exception {
        try (Response good = response(200, "image/png", -1, new Buffer().write(front));
             Response missing = response(204, "image/png", 0, new Buffer());
             Response broken = response(200, "image/png", -1, new Buffer().writeUtf8("broken"))) {
            assertCover(Color.RED, Mp3Cover.fromThumbnail(good));
            assertNull(Mp3Cover.fromThumbnail(missing));
            assertNull(Mp3Cover.fromThumbnail(broken));
        }
    }

    @Test public void skipsLegacyAudioAndOversizedResponses() throws Exception {
        Buffer audio = new Buffer().writeUtf8("audio");
        Buffer declared = new Buffer().writeUtf8("image");
        int limit = 8 * 1024 * 1024;
        try (Response legacy = response(200, "audio/mpeg", -1, audio);
             Response tooLarge = response(200, "image/png", limit + 1, declared);
             Response chunked = response(200, "image/png", -1, new Buffer().write(new byte[limit + 1]))) {
            assertNull(Mp3Cover.fromThumbnail(legacy));
            assertNull(Mp3Cover.fromThumbnail(tooLarge));
            assertEquals(5, audio.size());
            assertEquals(5, declared.size());
            assertNull(Mp3Cover.fromThumbnail(chunked));
        }
    }
}
