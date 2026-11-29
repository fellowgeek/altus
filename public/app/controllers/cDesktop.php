<?php
namespace app\controllers;

use app\models\DesktopChanges;

final class cDesktop extends \ohCRUD\DB {
    public $httpMethods = ['get' => ['GET']];
    public $permissions = ['object' => 2, 'get' => 2];

    public function get($request) {
        $this->setOutputType(\ohCRUD\Core::OUTPUT_JSON);
        $owner = (int) ($_SESSION['User']->ID ?? 0);
        if (!$owner || $this->config['DRIVER'] !== 'SQLITE') {
            $this->error('Desktop sync requires an authenticated SQLite library.', $owner ? 501 : 401);
        } else {
            $lock = DesktopChanges::lock();
            DesktopChanges::install($this->db);
            $head = DesktopChanges::cursor($this->db);
            $epoch = $this->db->query('SELECT epoch FROM DesktopIdentity')->fetchColumn();
            if (($request->revision_only ?? '') === '1') {
                $this->includeOutputHeader('Cache-Control: private, no-store');
                $this->data = ['revision' => $epoch . '/' . $head];
                $this->output();
                return;
            }
            $until = min($head, (int) ($request->until ?? $head));
            $stmt = $this->db->prepare('SELECT revision,kind,id,path,size,active FROM DesktopChanges
                WHERE revision>? AND revision<=? ORDER BY revision LIMIT 512');
            $stmt->execute([(int) ($request->after ?? 0), $until]);
            $this->data = ['epoch' => $epoch,
                'owner' => $owner, 'until' => $until, 'items' => $stmt->fetchAll(\PDO::FETCH_ASSOC)];
        }
        $this->output();
    }
}
