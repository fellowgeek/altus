<?php
namespace app\models;

use PDO;

// Journal writes share the transaction of the corresponding inventory row.
final class DesktopChanges {
    public static function install(PDO $db): void {
        if ($db->query("SELECT 1 FROM sqlite_master WHERE name='desktop_shared_item'")->fetchColumn()) {
            return;
        }
        // Existing Macs have already passed revisions from other creators.
        // Publish a complete current inventory above every saved account cursor.
        if ($db->query("SELECT 1 FROM sqlite_master WHERE name='DesktopIdentity'")->fetchColumn()) {
            $db->beginTransaction();
            try {
                foreach (['Folders' => 'folder', 'CloudFiles' => 'file'] as $table => $kind) {
                    $size = $kind === 'file' ? 'SIZE' : '0';
                    $db->exec("INSERT INTO DesktopChanges(owner,kind,id,path,size,active)
                        SELECT USER_ID,'$kind',ID,PATH,$size,STATUS FROM $table WHERE STATUS=1");
                }
                $db->exec('CREATE INDEX desktop_shared_item ON DesktopChanges(kind,id,revision)');
                $db->commit();
            } catch (\Throwable $error) {
                $db->rollBack();
                throw $error;
            }
            return;
        }
        new mFolders();
        new mCloudFiles();
        $db->beginTransaction();
        try {
            $db->exec("CREATE TABLE DesktopIdentity(epoch TEXT NOT NULL)");
            $db->exec("INSERT INTO DesktopIdentity VALUES(lower(hex(randomblob(16))))");
            $db->exec("CREATE TABLE DesktopChanges(revision INTEGER PRIMARY KEY AUTOINCREMENT,
                owner INTEGER, kind TEXT, id INTEGER, path TEXT, size INTEGER, active INTEGER)");
            $db->exec("CREATE INDEX desktop_owner_revision ON DesktopChanges(owner, revision)");
            $db->exec("CREATE INDEX desktop_shared_item ON DesktopChanges(kind,id,revision)");
            foreach (['Folders' => 'folder', 'CloudFiles' => 'file'] as $table => $kind) {
                $size = $kind === 'file' ? 'SIZE' : '0';
                $columns = 'owner,kind,id,path,size,active';
                $db->exec("INSERT INTO DesktopChanges($columns)
                    SELECT USER_ID,'$kind',ID,PATH,$size,STATUS FROM $table WHERE STATUS=1");
                $newSize = $kind === 'file' ? 'NEW.SIZE' : '0';
                $values = "NEW.USER_ID,'$kind',NEW.ID,NEW.PATH,$newSize,NEW.STATUS";
                $events = ['ins' => ['INSERT', ''],
                    'upd' => ['UPDATE OF PATH,STATUS', 'WHEN OLD.PATH IS NOT NEW.PATH OR OLD.STATUS IS NOT NEW.STATUS']];
                // Uploads can replace contents within the same second at the same size.
                if ($kind === 'file') {
                    $events['bytes'] = ['UPDATE OF SIZE,MTIME', 'WHEN OLD.STATUS IS NEW.STATUS AND OLD.PATH IS NEW.PATH'];
                }
                foreach ($events as $suffix => [$event, $when]) {
                    $db->exec("CREATE TRIGGER desktop_{$table}_$suffix AFTER $event ON $table $when BEGIN
                        INSERT INTO DesktopChanges($columns) VALUES($values); END");
                }
                $db->exec("CREATE TRIGGER desktop_{$table}_del AFTER DELETE ON $table BEGIN
                    INSERT INTO DesktopChanges($columns) VALUES(OLD.USER_ID,'$kind',OLD.ID,OLD.PATH,0,0); END");
            }
            $db->commit();
        } catch (\Throwable $e) {
            $db->rollBack();
            throw $e;
        }
    }

    // Hold this handle until the controller finishes its filesystem and SQL work.
    public static function lock(bool $exclusive = true) {
        $config = __OHCRUD_DB_CONFIG__;
        $path = $config['DRIVER'] === 'SQLITE' ? $config['SQLITE_DB'] . '.desktop-lock' :
            sys_get_temp_dir() . '/altus-sync-' . hash('sha256', __ALTUS_STORAGE_PATH__) . '.lock';
        $handle = @fopen($path, 'rb') ?: @fopen($path, 'c') ?: fopen($path, 'rb');
        if (!$handle || !flock($handle, $exclusive ? LOCK_EX : LOCK_SH)) {
            throw new \RuntimeException('Could not lock cloud storage.');
        }
        return $handle;
    }

    public static function cursor(PDO $db): int {
        return (int) $db->query('SELECT MAX(revision) FROM DesktopChanges')->fetchColumn();
    }

    public static function guard(\ohCRUD\DB $controller) {
        $lock = self::lock();
        $expected = $_SERVER['HTTP_X_ALTUS_CURSOR'] ?? null;
        if ($expected === null) { return $lock; }
        $db = $controller->db;
        $owner = (int) ($_SESSION['User']->ID ?? 0);
        if (!$owner || $controller->config['DRIVER'] !== 'SQLITE' ||
            !$db->query("SELECT 1 FROM sqlite_master WHERE name='desktop_shared_item'")->fetchColumn() ||
            !ctype_digit($expected) || self::cursor($db) !== (int) $expected ||
            $db->query('SELECT epoch FROM DesktopIdentity')->fetchColumn() !== ($_SERVER['HTTP_X_ALTUS_EPOCH'] ?? '')) {
            $controller->error('Cloud inventory changed. Refresh and retry.', 412);
            $controller->output();
            return false;
        }
        return $lock;
    }
}
