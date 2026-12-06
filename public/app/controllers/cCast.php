<?php
namespace app\controllers;

use app\models\mCloudFiles;

if (!isset($GLOBALS['OHCRUD'])) { die(); }

class cCast extends \ohCRUD\DB {
    public $httpMethods = ['tickets' => ['POST'], 'media' => ['GET', 'HEAD']];
    public $permissions = ['object' => __OHCRUD_PERMISSION_ALL__, 'tickets' => 2, 'media' => __OHCRUD_PERMISSION_ALL__];
    private const LIFETIME = 86400;

    // Some existing libraries index these extensions with a generic MIME type.
    private static function audioType($file): ?string {
        $types = ['mp3' => 'audio/mpeg', 'm4a' => 'audio/mp4', 'aac' => 'audio/aac',
            'wav' => 'audio/wav', 'flac' => 'audio/flac', 'ogg' => 'audio/ogg',
            'opus' => 'audio/ogg', 'wma' => 'audio/x-ms-wma'];
        $mime = strtolower(trim(explode(';', $file->MIME_TYPE ?? '')[0]));
        return $types[strtolower(pathinfo($file->NAME, PATHINFO_EXTENSION))]
            ?? (preg_match('@^audio/[a-z0-9.+-]+$@D', $mime) ? $mime : null);
    }

    private function accountKey(int $user): ?string {
        $stmt = $this->db->prepare('SELECT TOKEN FROM Users WHERE ID=? AND STATUS=1 AND PERMISSIONS <= 2');
        $stmt->execute([$user]);
        $row = $stmt->fetch(\PDO::FETCH_ASSOC);
        return $row ? hash_hmac('sha256', "cast-account|$user|" . $row['TOKEN'], __OHCRUD_SECRET__, true) : null;
    }

    private static function signature($file, int $expires, string $key): string {
        return hash_hmac('sha256', implode('|', [$file->ID, $file->PATH_HASH, $file->MTIME, $file->SIZE, $expires]), $key);
    }

    public function tickets($request) {
        $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
        $this->includeOutputHeader('Cache-Control: no-store');
        $user = (int) ($_SESSION['User']->ID ?? 0);
        $ids = $request->payload->ids ?? null;
        if (!$key = $this->accountKey($user)) {
            $this->error('Sign in to cast audio.', 403);
        } elseif (!is_array($ids) || !$ids || count($ids) > 100
            || array_filter($ids, static fn($id) => !is_int($id) || $id <= 0)) {
            $this->error('Select up to 100 audio files per request.', 400);
        } else {
            $files = new mCloudFiles();
            $expires = time() + self::LIFETIME;
            $tracks = [];
            foreach (array_unique($ids) as $id) {
                $file = $files->getFileById($id, $user);
                if (!$file || !($type = self::audioType($file))) continue;
                $tracks[$id] = ['type' => $type, 'query' => http_build_query([
                    'id' => $id, 'user' => $user, 'expires' => $expires, 'ticket' => self::signature($file, $expires, $key)
                ])];
            }
            $this->data = ['tracks' => (object) $tracks];
        }
        $this->output();
    }

    public function media($request) {
        $id = filter_var($_GET['id'] ?? null, FILTER_VALIDATE_INT);
        $user = filter_var($_GET['user'] ?? null, FILTER_VALIDATE_INT);
        $expires = filter_var($_GET['expires'] ?? null, FILTER_VALIDATE_INT);
        $ticket = $_GET['ticket'] ?? null;
        if ($id > 0 && $user > 0 && $expires > time() && $expires <= time() + self::LIFETIME
            && is_string($ticket) && strlen($ticket) === 64 && ($key = $this->accountKey($user))) {
            $file = (new mCloudFiles())->getFileById($id, $user);
            if ($file && hash_equals(self::signature($file, $expires, $key), $ticket) && ($type = self::audioType($file))) {
                if (session_status() === PHP_SESSION_ACTIVE) session_write_close();
                (new cStream())->serveIndexedFile($file, false, null, $type);
                return;
            }
        }
        $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
        $this->includeOutputHeader('Cache-Control: no-store');
        $this->error('This Cast link is unavailable. Reconnect to cast again.', 403);
        $this->output();
    }
}
