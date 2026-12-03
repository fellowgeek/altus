<?php
namespace app\components;

final class Mp3Cover {
    /** Read only the leading ID3 tag, bounded independently of the audio file size. */
    public static function read(string $path): ?string {
        $fp = @fopen($path, 'rb');
        if (!$fp) {
            return null;
        }
        try {
            $header = fread($fp, 10);
            if (strlen($header) !== 10 || substr($header, 0, 3) !== 'ID3') {
                return null;
            }
            $version = ord($header[3]);
            $flags = ord($header[5]);
            $size = self::syncSafe(substr($header, 6));
            if ($version < 2 || $version > 4 || $size <= 0 || $size > 8388608 || ($version === 2 && ($flags & 0x40))) {
                return null;
            }
            $tag = fread($fp, $size);
        } finally {
            fclose($fp);
        }
        if (strlen($tag) !== $size) {
            return null;
        }
        if ($version < 4 && ($flags & 0x80)) {
            $tag = str_replace("\xff\x00", "\xff", $tag);
        }
        $offset = 0;
        if ($flags & 0x40) {
            if (strlen($tag) < 4) {
                return null;
            }
            $offset = $version === 4 ? self::syncSafe(substr($tag, 0, 4)) : 4 + unpack('N', $tag)[1];
            if ($offset < 6) {
                return null;
            }
        }
        $headerSize = $version === 2 ? 6 : 10;
        $fallback = null;
        while ($offset + $headerSize <= strlen($tag)) {
            $frame = substr($tag, $offset, $headerSize);
            $id = substr($frame, 0, $version === 2 ? 3 : 4);
            $length = match ($version) {
                2 => unpack('N', "\0" . substr($frame, 3))[1],
                3 => unpack('N', substr($frame, 4, 4))[1],
                4 => self::syncSafe(substr($frame, 4, 4)),
            };
            $offset += $headerSize;
            if ($id[0] === "\0" || $length <= 0 || $length > strlen($tag) - $offset) {
                break;
            }
            $start = $offset;
            $offset += $length;
            if ($id !== 'APIC' && $id !== 'PIC') {
                continue;
            }
            $format = $version === 2 ? 0 : ord($frame[9]);
            if (($version === 3 && $format) || ($version === 4 && ($format & ~0x03))) {
                continue;
            }
            $picture = substr($tag, $start, $length);
            if ($version === 4 && (($flags & 0x80) || ($format & 2))) {
                $picture = str_replace("\xff\x00", "\xff", $picture);
            }
            if ($format & 1) {
                $picture = substr($picture, 4);
            }
            if (strlen($picture) < 4) {
                continue;
            }
            $mimeEnd = $version === 2 ? 3 : strpos($picture, "\0", 1);
            if ($mimeEnd === false || strlen($picture) < $mimeEnd + 3) {
                continue;
            }
            $type = ord($picture[$mimeEnd + 1]);
            $pos = $mimeEnd + 2;
            $unit = in_array(ord($picture[0]), [1, 2], true) ? 2 : 1;
            $terminator = str_repeat("\0", $unit);
            while ($pos + $unit <= strlen($picture) && substr($picture, $pos, $unit) !== $terminator) {
                $pos += $unit;
            }
            $bytes = substr($picture, $pos + $unit);
            $info = @getimagesizefromstring($bytes);
            if (!$info || !in_array($info[2], [IMAGETYPE_JPEG, IMAGETYPE_PNG, IMAGETYPE_GIF, IMAGETYPE_WEBP], true)
                || $info[0] * $info[1] > 16000000) {
                continue;
            }
            if ($type === 3) {
                return $bytes;
            }
            $fallback ??= $bytes;
        }
        return $fallback;
    }

    private static function syncSafe(string $bytes): int {
        $value = 0;
        foreach (unpack('C*', $bytes) as $byte) {
            if ($byte & 0x80) {
                return -1;
            }
            $value = ($value << 7) | $byte;
        }
        return $value;
    }
}
