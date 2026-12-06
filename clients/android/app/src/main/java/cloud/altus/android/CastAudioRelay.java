package cloud.altus.android;

import android.webkit.MimeTypeMap;
import fi.iki.elonen.NanoHTTPD;
import java.io.*;
import java.net.*;
import java.util.*;
import java.util.regex.*;
import org.json.JSONObject;
import static fi.iki.elonen.NanoHTTPD.Response.Status;

/** Session-scoped, read-only audio on the address this phone uses to reach the receiver. */
final class CastAudioRelay extends NanoHTTPD {
    static final class Track {
        final JSONObject row;
        final String type;
        final String path = "/" + UUID.randomUUID();
        final long size;

        Track(JSONObject row) throws Exception {
            this.row = row;
            size = row.getLong("SIZE");
            String name = row.getString("NAME");
            String mime = row.optString("MIME_TYPE");
            if (!mime.matches("audio/[a-zA-Z0-9.+-]+"))
                mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT));
            if (row.getLong("ID") <= 0 || size < 0 || mime == null || !mime.matches("audio/[a-zA-Z0-9.+-]+"))
                throw new IOException("This file has no playable audio type.");
            type = mime;
        }
    }

    private static final Pattern RANGE = Pattern.compile("bytes=([0-9]*)-([0-9]*)");
    private final Map<String, Track> paths = new HashMap<>();
    private final Map<Long, Track> tracks = new HashMap<>();
    private final String host;
    private final Cloud cloud;
    private final Library library;
    private volatile boolean closed;

    CastAudioRelay(InetAddress peer, List<JSONObject> rows, Cloud cloud, Library library) throws Exception {
        super(localAddress(peer), 0);
        this.cloud = cloud;
        this.library = library;
        host = getHostname().contains(":") ? "[" + getHostname() + "]" : getHostname();
        for (JSONObject row : rows) {
            Track track = new Track(row);
            tracks.put(row.getLong("ID"), track);
            paths.put(track.path, track);
        }
        setAsyncRunner(new DefaultAsyncRunner() {
            @Override public void exec(ClientHandler client) {
                if (getRunning().size() < 12) super.exec(client); else client.close();
            }
        });
    }

    private static String localAddress(InetAddress peer) throws IOException {
        if (peer == null) throw new IOException("Connect this phone and the Cast device to the same Wi-Fi.");
        try (DatagramSocket route = new DatagramSocket()) {
            route.connect(peer, 8009);
            return route.getLocalAddress().getHostAddress();
        }
    }

    Track track(long id) { return tracks.get(id); }
    String url(Track track) { return "http://" + host + ":" + getListeningPort() + track.path; }

    @Override public void stop() {
        closed = true;
        super.stop();
    }

    @Override protected boolean useGzipWhenAccepted(Response response) { return false; }

    private static Response reply(Status status) { return newFixedLengthResponse(status, MIME_PLAINTEXT, ""); }

    @Override public Response serve(IHTTPSession request) {
        Track track = paths.get(request.getUri());
        if (closed || cloud.retired || track == null) return reply(Status.NOT_FOUND);
        Method method = request.getMethod();
        if (method == Method.OPTIONS) {
            Response response = reply(Status.NO_CONTENT);
            response.addHeader("Access-Control-Allow-Origin", "*");
            response.addHeader("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS");
            response.addHeader("Access-Control-Allow-Headers", "Range");
            return response;
        }
        if (method != Method.GET && method != Method.HEAD) return reply(Status.METHOD_NOT_ALLOWED);
        String header = request.getHeaders().get("range");
        long start = 0, end = track.size - 1;
        if (header != null) {
            try {
                Matcher range = RANGE.matcher(header.trim());
                if (!range.matches() || track.size == 0) throw new NumberFormatException();
                if (range.group(1).isEmpty()) {
                    long suffix = Long.parseLong(range.group(2));
                    if (suffix == 0) throw new NumberFormatException();
                    start = Math.max(0, track.size - suffix);
                } else {
                    start = Long.parseLong(range.group(1));
                    if (!range.group(2).isEmpty()) end = Math.min(end, Long.parseLong(range.group(2)));
                    if (start > end) throw new NumberFormatException();
                }
            } catch (NumberFormatException e) {
                Response response = reply(Status.RANGE_NOT_SATISFIABLE);
                response.addHeader("Content-Range", "bytes */" + track.size);
                return response;
            }
        }
        try {
            long length = end - start + 1;
            InputStream body = method == Method.HEAD || length == 0 ? new ByteArrayInputStream(new byte[0]) : audio(track, start, end);
            Response response = newFixedLengthResponse(header == null ? Status.OK : Status.PARTIAL_CONTENT, track.type, body, length);
            if (header != null) response.addHeader("Content-Range", "bytes " + start + "-" + end + "/" + track.size);
            response.addHeader("Accept-Ranges", "bytes");
            response.addHeader("Cache-Control", "no-store");
            response.addHeader("Access-Control-Allow-Origin", "*");
            response.addHeader("Access-Control-Expose-Headers", "Accept-Ranges, Content-Length, Content-Range");
            response.addHeader("X-Content-Type-Options", "nosniff");
            response.closeConnection(true);
            return response;
        } catch (Exception e) { return reply(Status.SERVICE_UNAVAILABLE); }
    }

    private InputStream audio(Track track, long start, long end) throws Exception {
        cloud.active();
        File cached = library.favorites(cloud).cached(track.row);
        if (cached != null && cached.length() == track.size) {
            FileInputStream file = new FileInputStream(cached);
            try { file.getChannel().position(start); return file; }
            catch (IOException e) { file.close(); throw e; }
        }
        long id = track.row.getLong("ID");
        okhttp3.Request upstream = cloud.request(Cloud.API + "files/" + id + "/stream")
                .header("Range", "bytes=" + start + "-" + end).build();
        okhttp3.Response response = cloud.send(upstream);
        try {
            if (response.body() == null) throw new IOException("No audio returned.");
            InputStream input = response.body().byteStream();
            if (response.code() == 206) {
                String expected = "bytes " + start + "-" + end + "/" + track.size;
                if (!expected.equals(response.header("Content-Range"))) throw new IOException("The track changed.");
            } else if (response.code() == 200 && response.body().contentLength() == track.size) {
                for (long remaining = start; remaining > 0;) {
                    long skipped = input.skip(remaining);
                    if (skipped == 0) {
                        if (input.read() < 0) throw new EOFException();
                        skipped = 1;
                    }
                    remaining -= skipped;
                }
            } else { throw new IOException("The track is unavailable."); }
            return new FilterInputStream(input) {
                @Override public void close() { response.close(); }
            };
        } catch (Exception e) { response.close(); throw e; }
    }
}
