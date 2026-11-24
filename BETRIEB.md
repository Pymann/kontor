# Betrieb der gehosteten kontor-Instanz

Was auf dem Server läuft, wie man hinkommt, und was im Zweifel zu tun ist.
Angelegt in der Nacht 2026-11-24/25.

## Wo

| | |
|---|---|
| Adresse | `https://151.80.143.81:8443` — **IP, keine Domain** (Zertifikat trägt `IP:151.80.143.81`, dazu vorsorglich `DNS:kontor.datacreatures.net`) |
| Server | derselbe wie 9rooms (OVH, Ubuntu 26.04, 2 vCPU, 3,7 GB RAM, 38 GB Platte) |
| Verzeichnis | `/home/ubuntu/kontor` — Programm, `lib/`, `tls/`, `data/`, `logs/` |
| Dienst | systemd-Unit `kontor` (`User=ubuntu`, `Restart=on-failure`) |
| Log | `/home/ubuntu/kontor/logs/kontor.log` |
| Daten | `/home/ubuntu/kontor/data` — `cas/`, `exodus/`, `oci/`, `auth/`, `hooks/` |

9rooms bleibt davon unberührt: eigenes Verzeichnis, eigener Port, eigene Unit.
Kein Dienst von 9rooms wurde angefasst, kein Zertifikat geteilt.

## Wie man hinkommt

Alles, was Clients brauchen, liegt **lokal** in `test/kontor/tls/` (git-ignoriert):

```bash
cd .../test/kontor
CA=$PWD/tls/ca.crt
TOK=$(cat tls/admin-token)

curl --cacert $CA https://151.80.143.81:8443/api/v1/health
curl --cacert $CA -H "Authorization: Bearer $TOK" https://151.80.143.81:8443/api/v1/whoami
curl --cacert $CA -u "admin:$TOK" https://151.80.143.81:8443/v2/_catalog     # Registry
```

- **aiml-Programme**: `AIML_WSS_CA=$CA` setzen (aiml spec/32_2 §2.1).
- **cosmos-kontor**: `--ca-file $CA` (doc/spec/111 §111.12.2).
- **cosmos-Erklärung**: `kontor: { url: "https://151.80.143.81:8443", token: …, ca_file: tls/ca.crt }`.
- **skopeo**: `--cert-dir` mit der CA darin, `--creds admin:<token>`.

Anonym geht **nichts** (`auth.anonymous: none`): ohne Anmeldung ist jede Antwort 401.
Weitere Konten/Tokens legt man über die API an (README „Auth"), nicht auf dem Server.

## Deckel

In `data/kontor.yaml` (von `deploy.sh` geschrieben, beim nächsten Deploy ersetzt):
512 MiB je Body, 512 MiB Spool-Grenze, 32 gleichzeitige Verbindungen,
600 Verbindungen je IP und Minute. Die Platte hat 32 GB frei — ein Repository wächst,
also gehört `df -h` zu den Dingen, die man ab und zu ansieht.

## Handgriffe

```bash
./deploy.sh --verify     # von hier aus prüfen (health, /v2/, Klartext abgewiesen)
./deploy.sh              # neu ausliefern (data/ bleibt, Zertifikate bleiben)
./deploy.sh --remove     # Dienst stoppen und Unit entfernen; data/ bleibt liegen

ssh ubuntu@151.80.143.81 'tail -f ~/kontor/logs/kontor.log'
ssh ubuntu@151.80.143.81 'sudo systemctl status kontor'
ssh ubuntu@151.80.143.81 'sudo systemctl restart kontor'
```

## Wenn etwas nicht geht

- **`curl: (60) SSL certificate problem`** — ohne `--cacert tls/ca.crt` kann es nicht
  gehen; die CA ist privat. Mit `-k` zu arbeiten heißt, die Prüfung wegzuwerfen.
- **Antwort 000 / Verbindung zu** — entweder Klartext auf den TLS-Port (richtig
  abgewiesen) oder das Rate-Limit (600/Minute je IP) hat zugeschlagen.
- **Dienst startet nicht** — `logs/kontor.log` nennt die Ursache beim Namen: fehlendes
  Zertifikat, halber `tls:`-Block, unbrauchbare CA, belegter Port. kontor fällt in
  keinem dieser Fälle auf Klartext zurück (Rückgabe 2).
- **Zertifikat läuft ab** (825 Tage, also 2029) — `rm tls/server.crt tls/server.key`,
  dann `./deploy.sh`: es wird neu ausgestellt, **die CA bleibt**, Clients merken nichts.
  Verliert man `tls/ca.key`, muss auch die CA neu und jeder Client den neuen
  `ca.crt` bekommen.
- **Token verloren** — `tls/admin-token` ist die einzige Kopie, auf dem Server liegt
  sie in `kontor.env` (Modus 600). Beides weg: Datei löschen, `./deploy.sh` erzeugt ein
  neues; die alten Konten in `data/auth/` bleiben bestehen.

## Zwischenfall 2026-11-24, erste Auslieferung

Die erste Instanz lief ~20 Minuten mit einem **erratbaren Admin-Token**: `admin_token()`
in `deploy.sh` gab das Token über **stdout** zurück und schrieb seine Meldung über
`info` auf denselben Kanal.  In `kontor.env` landete damit die Meldung als Wert
(`KONTOR_ADMIN_TOKEN=[deploy] neues Admin-Token in tls/admin-token`, 45 Zeichen), das
echte Token in einer zweiten Zeile, die systemd ignoriert.  kontor hat die Meldung
brav als Bootstrap-Token installiert — `sha256` der Zeichenkette war der Dateiname in
`data/auth/tokens/`.  Aufgefallen ist es, weil `deploy.sh --verify` am Ende `whoami`
mit dem echten Token versucht und `unauthorized` bekam.

Behoben: `info` schreibt nach stderr, `install_service` weist alles ab, was nicht
64 Hex-Zeichen ist, das falsche Token wurde vom Server gelöscht und ein neues
erzeugt.  Gelernt: eine Funktion, die einen Wert über stdout zurückgibt, darf auf
stdout nichts anderes sagen — und ein Bootstrap-Geheimnis gehört geprüft, nicht
geglaubt.

## Offen

- Backup: `./backup_data.sh` holt `data/` nach `../kontor_backups/<zeit>/` und prüft
  Dateizahl und Bytes gegen den Server (`--stop-service` für eine garantiert
  konsistente Kopie, `--list`, `--dry-run`). Es läuft **nicht** von selbst — ein
  Cron-Eintrag oder ein `/loop` wäre der nächste Schritt.
- Port 8443 ist in `ufw` für **jeden** offen. Da anonym nichts geht, ist das vertretbar;
  wer es engführen will: `sudo ufw delete allow 8443/tcp && sudo ufw allow from <IP> to any port 8443 proto tcp`.
- Kein Let's-Encrypt-Zertifikat, weil es keinen A-Record gibt. Sobald
  `kontor.datacreatures.net` auf die IP zeigt, gilt dasselbe Zertifikat auch unter dem
  Namen (der DNS-Name steht in der SAN); ein öffentlich vertrautes Zertifikat wäre dann
  der nächste Schritt, und Clients bräuchten die CA nicht mehr.
