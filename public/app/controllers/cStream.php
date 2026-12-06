<?php
namespace app\controllers;

use app\models\mCloudFiles;
use app\controllers\cFolders;

// Prevent direct access to this class.
if (isset($GLOBALS['OHCRUD']) == false) { die(); }

// Controller cStream - HTTP 206 Range streaming, inline preview, and secure file downloads.
class cStream extends \ohCRUD\DB {

    public $httpMethods = [
        'get' => ['GET', 'HEAD'],
        'stream' => ['GET', 'HEAD'],
        'thumb' => ['GET', 'HEAD'],
        'download' => ['GET', 'HEAD'],
        'batchDownload' => ['GET', 'POST', 'HEAD'],
    ];

    public $permissions = [
        'object' => 2,
        'get' => 2,
        'stream' => 2,
        'thumb' => 2,
        'download' => 2,
        'batchDownload' => 2,
    ];

    /**
     * GET /api/v1/stream/:id or /api/v1/stream?id=:id
     */
    public function get($request) {
        $fileId = isset($request->id) ? (int) $request->id : 0;
        if ($fileId <= 0) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('File not found.', 404);
            $this->output();
            return;
        }
        if (!empty($request->thumb) && $request->thumb !== '0' && $request->thumb !== 'false') {
            $this->serveThumbnail($fileId, $request);
            return;
        }
        $this->serveFile($fileId, false);
    }

    /**
     * Streams file inline with RFC 7233 HTTP 206 Byte-Range support, or serves a cached thumbnail when ?thumb=1 is set.
     * Accessible via GET /api/v1/files/:id/stream or cStream::stream($request)
     */
    public function stream($request) {
        $fileId = isset($request->id) ? (int) $request->id : 0;
        if (!empty($request->thumb) && $request->thumb !== '0' && $request->thumb !== 'false') {
            $this->serveThumbnail($fileId, $request);
            return;
        }
        $this->serveFile($fileId, false);
    }

    /**
     * Generates, caches, and serves an optimized image thumbnail.
     * Accessible via GET /api/v1/files/:id/thumb or GET /api/v1/files/:id/stream?thumb=1
     */
    public function thumb($request) {
        $fileId = isset($request->id) ? (int) $request->id : 0;
        $this->serveThumbnail($fileId, $request);
    }

    /**
     * Downloads file as attachment with Content-Disposition.
     * Accessible via GET /api/v1/files/:id/download or cStream::downloadFile($id)
     */
    public function download($request) {
        $fileId = isset($request->id) ? (int) $request->id : 0;
        $this->serveFile($fileId, true);
    }

    /**
     * Serves file with byte-range streaming or download disposition.
     */
    public function serveFile(int $fileId, bool $asDownload = false) {
        $userId = isset($_SESSION['User']->ID) ? (int) $_SESSION['User']->ID : 2;

        if ($fileId <= 0) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('File ID is required.', 400);
            $this->output();
            return;
        }

        if (isset($_SERVER['HTTP_X_ALTUS_REVISION'])) {
            $lock = \app\models\DesktopChanges::lock(false);
            $version = $this->db->prepare("SELECT MAX(revision) FROM DesktopChanges WHERE kind='file' AND id=?");
            $version->execute([$fileId]);
            if ((string) $version->fetchColumn() !== $_SERVER['HTTP_X_ALTUS_REVISION'] ||
                $this->db->query('SELECT epoch FROM DesktopIdentity')->fetchColumn() !== ($_SERVER['HTTP_X_ALTUS_EPOCH'] ?? '')) {
                http_response_code(412);
                return;
            }
        }
        $mCloudFiles = new mCloudFiles();
        $file = $mCloudFiles->getFileById($fileId, $userId);
        if (!$file) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('File not found.', 404);
            $this->output();
            return;
        }

        $this->serveIndexedFile($file, $asDownload, $lock ?? null);
    }

    public function serveIndexedFile(object $file, bool $asDownload, $lock = null, ?string $castAudioType = null) {
        $physicalPath = cFolders::resolvePhysicalPath($file->PATH);
        if ($physicalPath === false || !file_exists($physicalPath) || !is_readable($physicalPath)) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('Physical file not found or unreadable on storage.', 404);
            $this->output();
            return;
        }

        $fileSize = filesize($physicalPath);
        $mimeType = $castAudioType ?? ($file->MIME_TYPE ?: mCloudFiles::detectMimeType($physicalPath));
        $fileName = $file->NAME;

        // Clean output buffers
        while (ob_get_level() > 0) {
            ob_end_clean();
        }

        $normalizedMime = strtolower(trim(explode(';', $mimeType)[0]));
        // Native PDF viewers cannot reliably render a sandboxed document.
        // Keep the exception limited to PDF responses with a matching file signature.
        $isPdf = $normalizedMime === 'application/pdf'
            && file_get_contents($physicalPath, false, null, 0, 5) === '%PDF-';
        if ($normalizedMime === 'application/pdf' && !$isPdf) {
            $asDownload = true;
        }
        if ($isPdf && !$asDownload) {
            // Native viewers fetch additional byte ranges from the same stream URL.
            header("Content-Security-Policy: default-src 'none'; connect-src 'self'; object-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'self'");
        } else {
            // Other raw uploads remain sandboxed, including active documents.
            header("Content-Security-Policy: sandbox; default-src 'none'");
        }
        header('X-Content-Type-Options: nosniff');
        header('Referrer-Policy: no-referrer');
        $inlineTypes = [
            'image/jpeg', 'image/png', 'image/gif', 'image/webp', 'image/avif',
            'video/mp4', 'video/webm', 'video/quicktime', 'audio/mpeg', 'audio/wav',
            'audio/ogg', 'audio/mp4', 'audio/flac', 'application/pdf', 'text/plain',
        ];
        if ($castAudioType === null && !in_array($normalizedMime, $inlineTypes, true)) {
            $asDownload = true;
        }

        // Handle attachment download
        if ($asDownload) {
            header('Content-Type: ' . $mimeType);
            header('Content-Disposition: attachment; filename="' . rawurlencode($fileName) . '"; filename*=UTF-8\'\'' . rawurlencode($fileName));
            header('Content-Length: ' . $fileSize);
            header('Cache-Control: private, no-transform, no-store, must-revalidate');
            header('Pragma: no-cache');
            header('Expires: 0');
            $stream = fopen($physicalPath, 'rb');
            if ($stream) {
                // The opened inode remains readable across an atomic upload or rename.
                if (isset($lock)) { flock($lock, LOCK_UN); }
                fpassthru($stream);
                fclose($stream);
            }
            exit;
        }

        // Inline preview & streaming headers
        header('Content-Type: ' . $mimeType);
        header('Content-Disposition: inline; filename="' . rawurlencode($fileName) . '"; filename*=UTF-8\'\'' . rawurlencode($fileName));
        header('Accept-Ranges: bytes');
        header($castAudioType === null ? 'Cache-Control: private, max-age=86400' : 'Cache-Control: private, no-store');

        $range = $_SERVER['HTTP_RANGE'] ?? null;

        // Non-range request: stream entire file
        if (empty($range) || !preg_match('/^bytes=(\d*)-(\d*)$/', $range, $matches)) {
            header('Content-Length: ' . $fileSize);
            if (($_SERVER['REQUEST_METHOD'] ?? '') === 'HEAD') exit;
            $fp = fopen($physicalPath, 'rb');
            if ($fp) {
                while (!feof($fp)) {
                    echo fread($fp, 65536); // 64KB buffer
                    flush();
                }
                fclose($fp);
            }
            exit;
        }

        // RFC 7233 HTTP 206 Partial Content Range handling
        if ($matches[1] === '') {
            // A suffix range requests the last N bytes, not bytes 0 through N.
            $suffixLength = (int) $matches[2];
            $start = max(0, $fileSize - $suffixLength);
            $end = $fileSize - 1;
        } else {
            $start = (int) $matches[1];
            $end = ($matches[2] !== '') ? min((int) $matches[2], $fileSize - 1) : ($fileSize - 1);
        }

        if ($start > $end || $start >= $fileSize || $end >= $fileSize) {
            header('HTTP/1.1 416 Range Not Satisfiable');
            header('Content-Range: bytes */' . $fileSize);
            exit;
        }

        $length = $end - $start + 1;

        header('HTTP/1.1 206 Partial Content');
        header("Content-Range: bytes {$start}-{$end}/{$fileSize}");
        header('Content-Length: ' . $length);
        if (($_SERVER['REQUEST_METHOD'] ?? '') === 'HEAD') exit;

        $fp = fopen($physicalPath, 'rb');
        if ($fp) {
            fseek($fp, $start);
            $bytesRemaining = $length;
            $bufferSize = 65536; // 64KB buffer preventing memory exhaustion

            while ($bytesRemaining > 0 && !feof($fp)) {
                $readSize = min($bufferSize, $bytesRemaining);
                $buffer = fread($fp, $readSize);
                echo $buffer;
                flush();
                $bytesRemaining -= strlen($buffer);
            }
            fclose($fp);
        }
        exit;
    }

    /**
     * Generates, caches in __OHCRUD_CACHE_PATH__/thumbs/, and serves a resized WebP/JPEG thumbnail.
     * Gracefully falls back to serveFile() for non-raster formats (e.g. SVG) or if GD processing fails.
     */
    public function serveThumbnail(int $fileId, ?object $request = null) {
        $userId = isset($_SESSION['User']->ID) ? (int) $_SESSION['User']->ID : 2;

        if ($fileId <= 0) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('File ID is required.', 400);
            $this->output();
            return;
        }

        $mCloudFiles = new mCloudFiles();
        $file = $mCloudFiles->getFileById($fileId, $userId);
        if (!$file) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('File not found.', 404);
            $this->output();
            return;
        }

        $physicalPath = cFolders::resolvePhysicalPath($file->PATH);
        if ($physicalPath === false || !file_exists($physicalPath) || !is_readable($physicalPath)) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('Physical file not found or unreadable on storage.', 404);
            $this->output();
            return;
        }

        $mimeType = !empty($file->MIME_TYPE) ? $file->MIME_TYPE : mCloudFiles::detectMimeType($physicalPath);

        $isMp3 = strtolower(pathinfo($physicalPath, PATHINFO_EXTENSION)) === 'mp3' || $mimeType === 'audio/mpeg';
        // Vector images (SVG) or non-GD environments fall back directly to inline stream
        if (!$isMp3 && ($mimeType === 'image/svg+xml' || !function_exists('imagecreatetruecolor'))) {
            $this->serveFile($fileId, false);
            return;
        }

        $maxWidth = isset($request->w) ? max(16, min(1920, (int) $request->w)) : 400;
        $maxHeight = isset($request->h) ? max(16, min(1920, (int) $request->h)) : 400;
        $quality = isset($request->q) ? max(10, min(100, (int) $request->q)) : 80;

        $mtime = (int) ($file->MTIME ?: @filemtime($physicalPath));
        $fileSize = (int) ($file->SIZE ?: @filesize($physicalPath));

        $useWebp = function_exists('imagewebp');
        $outExt = $useWebp ? 'webp' : 'jpg';
        $outMime = $useWebp ? 'image/webp' : 'image/jpeg';

        $baseCachePath = defined('__OHCRUD_CACHE_PATH__') ? rtrim(__OHCRUD_CACHE_PATH__, '/') . '/' : sys_get_temp_dir() . '/';
        $cacheDir = $baseCachePath . 'thumbs/';
        if (!is_dir($cacheDir)) {
            @mkdir($cacheDir, 0775, true);
        }

        $cacheKey = md5("altus_thumb_{$file->ID}_{$mtime}_{$fileSize}_{$maxWidth}x{$maxHeight}_q{$quality}_{$outExt}");
        $cacheFile = $cacheDir . $cacheKey . '.' . $outExt;

        // Serve directly from cache if available
        if (file_exists($cacheFile) && is_readable($cacheFile) && filesize($cacheFile) > 0) {
            $this->sendCachedThumbnail($cacheFile, $outMime, $cacheKey);
            return;
        }

        // Inspect source image metadata
        $cover = null;
        if ($isMp3) {
            $cover = \app\components\Mp3Cover::read($physicalPath);
            if ($cover === null) {
                header('Cache-Control: private, max-age=300');
                http_response_code(204);
                exit;
            }
        }
        $imageInfo = $isMp3 ? getimagesizefromstring($cover) : @getimagesize($physicalPath);
        $fallback = function () use ($isMp3, $cover, $imageInfo, $fileId) {
            if ($isMp3) {
                header("Content-Security-Policy: sandbox; default-src 'none'");
                header('X-Content-Type-Options: nosniff');
                header('Cache-Control: private, max-age=86400');
                header('Content-Type: ' . $imageInfo['mime']);
                echo $cover;
                exit;
            }
            $this->serveFile($fileId, false);
        };
        if ($isMp3 && !function_exists('imagecreatetruecolor')) {
            $fallback();
            return;
        }
        if (!$imageInfo || empty($imageInfo[0]) || empty($imageInfo[1])) {
            $fallback();
            return;
        }

        $origW = (int) $imageInfo[0];
        $origH = (int) $imageInfo[1];
        $detectedMime = $imageInfo['mime'] ?? $mimeType;

        // Guard against decompression bombs (> 64 megapixels)
        if (($origW * $origH) > 64000000) {
            $fallback();
            return;
        }

        $sourceImage = $isMp3 ? @imagecreatefromstring($cover) : match ($detectedMime) {
            'image/jpeg' => @imagecreatefromjpeg($physicalPath),
            'image/png' => @imagecreatefrompng($physicalPath),
            'image/gif' => @imagecreatefromgif($physicalPath),
            'image/webp' => function_exists('imagecreatefromwebp') ? @imagecreatefromwebp($physicalPath) : false,
            default => false
        };

        if (!$sourceImage) {
            $fallback();
            return;
        }

        // Handle EXIF orientation for JPEGs if exif extension is available
        if (!$isMp3 && $detectedMime === 'image/jpeg' && function_exists('exif_read_data')) {
            $exif = @exif_read_data($physicalPath);
            $orientation = (int) ($exif['Orientation'] ?? 1);
            if ($orientation === 3) {
                $rotated = @imagerotate($sourceImage, 180, 0);
                if ($rotated) {
                    $sourceImage = $rotated;
                }
            } elseif ($orientation === 6) {
                $rotated = @imagerotate($sourceImage, -90, 0);
                if ($rotated) {
                    $sourceImage = $rotated;
                    [$origW, $origH] = [$origH, $origW];
                }
            } elseif ($orientation === 8) {
                $rotated = @imagerotate($sourceImage, 90, 0);
                if ($rotated) {
                    $sourceImage = $rotated;
                    [$origW, $origH] = [$origH, $origW];
                }
            }
        }

        // Calculate proportional dimensions without upscaling smaller images
        $ratio = min($maxWidth / $origW, $maxHeight / $origH, 1.0);
        $newW = max(1, (int) round($origW * $ratio));
        $newH = max(1, (int) round($origH * $ratio));

        $thumbImage = imagecreatetruecolor($newW, $newH);
        if (!$thumbImage) {
            unset($sourceImage);
            $fallback();
            return;
        }

        // Preserve alpha transparency for PNG, WebP, and GIF
        imagealphablending($thumbImage, false);
        imagesavealpha($thumbImage, true);
        $transparent = imagecolorallocatealpha($thumbImage, 0, 0, 0, 127);
        imagefill($thumbImage, 0, 0, $transparent);

        imagecopyresampled($thumbImage, $sourceImage, 0, 0, 0, 0, $newW, $newH, $origW, $origH);

        $saved = false;
        if (is_dir($cacheDir) && is_writable($cacheDir)) {
            $tmpFile = $cacheFile . '.' . uniqid('', true) . '.tmp';
            if ($useWebp) {
                $saved = @imagewebp($thumbImage, $tmpFile, $quality);
            } else {
                $saved = @imagejpeg($thumbImage, $tmpFile, $quality);
            }
            if ($saved && file_exists($tmpFile)) {
                @rename($tmpFile, $cacheFile);
            } else {
                @unlink($tmpFile);
            }
        }

        unset($sourceImage, $thumbImage);

        if (file_exists($cacheFile) && is_readable($cacheFile) && filesize($cacheFile) > 0) {
            $this->sendCachedThumbnail($cacheFile, $outMime, $cacheKey);
            return;
        }

        // Fallback if cache directory wasn't writable
        $fallback();
    }

    /**
     * Outputs a cached thumbnail file with ETag, HTTP 304 Not Modified support, and long-lived private cache headers.
     */
    private function sendCachedThumbnail(string $cacheFile, string $mimeType, string $cacheKey): void {
        while (ob_get_level() > 0) {
            ob_end_clean();
        }

        $etag = '"' . $cacheKey . '"';
        $ifNoneMatch = isset($_SERVER['HTTP_IF_NONE_MATCH']) ? trim($_SERVER['HTTP_IF_NONE_MATCH']) : '';

        header_remove('Pragma');
        header('Cache-Control: private, max-age=2592000, immutable');
        header('ETag: ' . $etag);

        if ($ifNoneMatch === $etag || $ifNoneMatch === 'W/' . $etag) {
            header('HTTP/1.1 304 Not Modified');
            exit;
        }

        header('Content-Type: ' . $mimeType);
        header('Content-Length: ' . filesize($cacheFile));
        readfile($cacheFile);
        exit;
    }

    /**
     * Batch download: creates a temporary ZIP archive containing selected files.
     * POST /api/v1/files/download or GET with ?file_ids=1,2,3
     */
    public function batchDownload($request) {
        $userId = isset($_SESSION['User']->ID) ? (int) $_SESSION['User']->ID : 2;

        $payload = $request->payload ?? null;
        $fileIds = $payload->file_ids ?? $request->file_ids ?? $_REQUEST['file_ids'] ?? [];
        if (is_string($fileIds)) {
            $fileIds = array_filter(array_map('intval', explode(',', $fileIds)));
        }

        if (empty($fileIds)) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('file_ids parameter is required.', 400);
            $this->output();
            return;
        }

        $mCloudFiles = new mCloudFiles();
        $filesToZip = [];

        foreach ($fileIds as $id) {
            $file = $mCloudFiles->getFileById((int) $id, $userId);
            if ($file) {
                $physPath = cFolders::resolvePhysicalPath($file->PATH);
                if ($physPath && file_exists($physPath)) {
                    $filesToZip[] = [
                        'name' => $file->NAME,
                        'path' => $physPath
                    ];
                }
            }
        }

        if (empty($filesToZip)) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('No matching files found to archive.', 404);
            $this->output();
            return;
        }

        $zipFile = tempnam(sys_get_temp_dir(), 'altus_zip_') . '.zip';

        if (class_exists('\ZipArchive')) {
            $zip = new \ZipArchive();
            if ($zip->open($zipFile, \ZipArchive::CREATE | \ZipArchive::OVERWRITE) !== true) {
                $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
                $this->error('Failed to create ZIP archive.', 500);
                $this->output();
                return;
            }

            foreach ($filesToZip as $item) {
                $zip->addFile($item['path'], $item['name']);
            }
            $zip->close();
        } elseif (!self::createZipArchive($zipFile, $filesToZip)) {
            $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
            $this->error('Failed to create ZIP archive.', 500);
            $this->output();
            return;
        }

        while (ob_get_level() > 0) {
            ob_end_clean();
        }

        header('Content-Type: application/zip');
        header('Content-Disposition: attachment; filename="altus_download_' . date('Ymd_His') . '.zip"');
        header('Content-Length: ' . filesize($zipFile));
        header('Cache-Control: private, no-store, no-cache, must-revalidate');

        readfile($zipFile);
        @unlink($zipFile);
        exit;
    }

    /**
     * Streams multiple files into a valid PKZIP archive without requiring ext-zip.
     */
    private static function createZipArchive(string $zipFile, array $filesToZip): bool {
        $fp = @fopen($zipFile, 'wb');
        if (!$fp) {
            return false;
        }

        $centralDirectory = '';
        $offset = 0;
        $count = 0;

        foreach ($filesToZip as $item) {
            $path = $item['path'];
            $name = $item['name'];
            if (!is_readable($path)) {
                continue;
            }

            $size = (int) filesize($path);
            $crc = (int) hexdec(hash_file('crc32b', $path));
            $nameLen = strlen($name);

            // Local file header (PK\x03\x04, store method 0 for zero-overhead streaming)
            $localHeader = pack(
                'VvvvvvVVVvv',
                0x04034b50,
                20,
                0,
                0,
                0,
                0,
                $crc,
                $size,
                $size,
                $nameLen,
                0
            ) . $name;

            fwrite($fp, $localHeader);

            $in = @fopen($path, 'rb');
            if ($in) {
                stream_copy_to_stream($in, $fp);
                fclose($in);
            }

            // Central directory file header (PK\x01\x02)
            $centralDirectory .= pack(
                'VvvvvvvVVVvvvvvVV',
                0x02014b50,
                20,
                20,
                0,
                0,
                0,
                0,
                $crc,
                $size,
                $size,
                $nameLen,
                0,
                0,
                0,
                0,
                32,
                $offset
            ) . $name;

            $offset += strlen($localHeader) + $size;
            $count++;
        }

        $cdSize = strlen($centralDirectory);
        fwrite($fp, $centralDirectory);

        // End of central directory record (PK\x05\x06)
        $eocd = pack(
            'VvvvvVVv',
            0x06054b50,
            0,
            0,
            $count,
            $count,
            $cdSize,
            $offset,
            0
        );
        fwrite($fp, $eocd);
        fclose($fp);

        return $count > 0;
    }
}
