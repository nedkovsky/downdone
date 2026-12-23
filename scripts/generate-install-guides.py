#!/usr/bin/env python3
"""Generate platform-specific, 17-language installation guides for macOS DMG and Windows NSIS."""

import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
SITE_LOCALES = ROOT / "Server/signaling/public/assets/site-locales.json"
MAC_DIR = ROOT / "docs/install/macos"
WIN_DIR = ROOT / "docs/install/windows"

APPLE_GUIDE_URL = "https://support.apple.com/en-us/102445"
RELEASES_URL = "https://github.com/nedkovsky/downdone/releases"

LANGUAGES = [
    ("en", "English.txt"),
    ("ru", "Русский.txt"),
    ("zh-Hans", "简体中文.txt"),
    ("zh-Hant", "繁體中文.txt"),
    ("es", "Español.txt"),
    ("de", "Deutsch.txt"),
    ("fr", "Français.txt"),
    ("it", "Italiano.txt"),
    ("nl", "Nederlands.txt"),
    ("pl", "Polski.txt"),
    ("pt-BR", "Português (Brasil).txt"),
    ("tr", "Türkçe.txt"),
    ("uk", "Українська.txt"),
    ("id", "Bahasa Indonesia.txt"),
    ("vi", "Tiếng Việt.txt"),
    ("ja", "日本語.txt"),
    ("ko", "한국어.txt"),
]

EN_STEPS = {
    "installMac1": "Open the downloaded DMG, drag DownDone into Applications, then open it from there.",
    "installMac2": "If macOS says it can’t verify DownDone, dismiss the alert. Go to System Settings → Privacy & Security → Open Anyway and confirm in the macOS dialog. This approves just this copy of DownDone.",
    "installMac3": "If the system asks for access to the login keychain, enter the password you use to sign in to your Mac in that macOS dialog and select Allow. This gives DownDone access to its saved connection credentials.",
    "installWindows1": "Open the downloaded DownDone-Windows-x64-setup.exe installer.",
    "installWindows2": "If Microsoft Defender SmartScreen shows Windows protected your PC, select More info → Run anyway to allow the installer to run. Then follow the setup wizard.",
}

EXTRA = {
    "en": {
        "mac_title": "DownDone — macOS Installation Guide",
        "mac_steps": "Installation",
        "mac_apple_note": "Apple’s official guide:",
        "mac_req_title": "Requirements & Updates",
        "mac_req": "Requires macOS 15 or newer (Apple Silicon or Intel). Gatekeeper stays enabled. Apple Silicon builds update automatically in Settings → Updates. Intel builds are updated manually from GitHub Releases:",
        "win_title": "DownDone — Windows Installation Guide",
        "win_steps": "Installation",
        "win_comp_title": "First Launch & Components",
        "win_comp": "After launching DownDone, install optional download engines (rclone, aria2, yt-dlp, FFmpeg) from Settings → Components.",
        "win_fw_title": "Windows Defender Firewall",
        "win_fw": "If Windows Defender Firewall prompts when using Nearby Devices (LAN), Phone QR, FTP, or BitTorrent, allow access on your private/home network.",
        "win_upd_title": "Updates & Releases",
        "win_upd": "Signed automatic updates are available in Settings → Updates. You can also download the latest release manually from:",
    },
    "ru": {
        "mac_title": "DownDone — Инструкция по установке на macOS",
        "mac_steps": "Установка",
        "mac_apple_note": "Официальная инструкция Apple:",
        "mac_req_title": "Требования и обновления",
        "mac_req": "Требуется macOS 15 или новее (Apple Silicon или Intel). Защита Gatekeeper остаётся включённой. Сборки для Apple Silicon обновляются автоматически в «Настройки → Обновления». Сборки для Intel обновляются вручную со страницы релизов:",
        "win_title": "DownDone — Инструкция по установке на Windows",
        "win_steps": "Установка",
        "win_comp_title": "Первый запуск и компоненты",
        "win_comp": "После запуска DownDone установите нужные движки загрузки (rclone, aria2, yt-dlp, FFmpeg) в разделе «Настройки → Компоненты».",
        "win_fw_title": "Брандмауэр Защитника Windows",
        "win_fw": "Если брандмауэр запросит разрешение при использовании «Устройства рядом» (LAN), QR-подключения телефона, FTP или BitTorrent, разрешите доступ в частной (домашней) сети.",
        "win_upd_title": "Обновления и релизы",
        "win_upd": "Подписанные автоматические обновления доступны в разделе «Настройки → Обновления». Также актуальную версию можно скачать вручную:",
    },
    "zh-Hans": {
        "mac_title": "DownDone — macOS 安装指南",
        "mac_steps": "安装步骤",
        "mac_apple_note": "Apple 官方说明：",
        "mac_req_title": "系统要求与更新",
        "mac_req": "需要 macOS 15 或更高版本（Apple Silicon 或 Intel）。Gatekeeper 保护会保持开启。Apple Silicon 版本可在“设置 → 更新”中自动更新；Intel 版本请从发布页面手动更新：",
        "win_title": "DownDone — Windows 安装指南",
        "win_steps": "安装步骤",
        "win_comp_title": "首次启动与组件",
        "win_comp": "启动 DownDone 后，请在“设置 → 组件”中按需安装下载引擎（rclone、aria2、yt-dlp、FFmpeg）。",
        "win_fw_title": "Windows Defender 防火墙",
        "win_fw": "如果在使用“附近设备”（LAN）、手机扫码、FTP 或 BitTorrent 时防火墙弹出提示，请允许在专用（家庭）网络中访问。",
        "win_upd_title": "更新与发布",
        "win_upd": "可在“设置 → 更新”中获取经签名的自动更新，也可前往以下页面手动下载最新版本：",
    },
    "zh-Hant": {
        "mac_title": "DownDone — macOS 安裝指南",
        "mac_steps": "安裝步驟",
        "mac_apple_note": "Apple 官方說明：",
        "mac_req_title": "系統需求與更新",
        "mac_req": "需要 macOS 15 或更新版本（Apple Silicon 或 Intel）。Gatekeeper 防護會保持開啟。Apple Silicon 版本可在「設定 → 更新」自動更新；Intel 版本請從發佈頁面手動更新：",
        "win_title": "DownDone — Windows 安裝指南",
        "win_steps": "安裝步驟",
        "win_comp_title": "首次啟動與元件",
        "win_comp": "啟動 DownDone 後，請在「設定 → 元件」依需求安裝下載引擎（rclone、aria2、yt-dlp、FFmpeg）。",
        "win_fw_title": "Windows Defender 防火牆",
        "win_fw": "如果在使用「附近裝置」（LAN）、手機 QR、FTP 或 BitTorrent 時防火牆跳出提示，請允許在私人（家用）網路中存取。",
        "win_upd_title": "更新與發佈",
        "win_upd": "可在「設定 → 更新」取得已簽署的自動更新，也可從以下頁面手動下載最新版本：",
    },
    "es": {
        "mac_title": "DownDone — Guía de instalación para macOS",
        "mac_steps": "Instalación",
        "mac_apple_note": "Guía oficial de Apple:",
        "mac_req_title": "Requisitos y actualizaciones",
        "mac_req": "Requiere macOS 15 o posterior (Apple Silicon o Intel). Gatekeeper permanece activado. Las versiones para Apple Silicon se actualizan automáticamente en Ajustes → Actualizaciones. Las versiones Intel se actualizan manualmente desde:",
        "win_title": "DownDone — Guía de instalación para Windows",
        "win_steps": "Instalación",
        "win_comp_title": "Primer inicio y componentes",
        "win_comp": "Tras abrir DownDone, instala los motores de descarga opcionales (rclone, aria2, yt-dlp, FFmpeg) en Ajustes → Componentes.",
        "win_fw_title": "Firewall de Windows Defender",
        "win_fw": "Si el firewall solicita permiso al usar Dispositivos cercanos (LAN), QR del teléfono, FTP o BitTorrent, permite el acceso en tu red privada/doméstica.",
        "win_upd_title": "Actualizaciones y versiones",
        "win_upd": "Las actualizaciones automáticas firmadas están disponibles en Ajustes → Actualizaciones. También puedes descargar manualmente la última versión en:",
    },
    "de": {
        "mac_title": "DownDone — Installationsanleitung für macOS",
        "mac_steps": "Installation",
        "mac_apple_note": "Offizielle Apple-Anleitung:",
        "mac_req_title": "Voraussetzungen & Updates",
        "mac_req": "Erfordert macOS 15 oder neuer (Apple Silicon oder Intel). Gatekeeper bleibt aktiviert. Apple-Silicon-Versionen aktualisieren sich automatisch unter Einstellungen → Updates. Intel-Versionen werden manuell aktualisiert über:",
        "win_title": "DownDone — Installationsanleitung für Windows",
        "win_steps": "Installation",
        "win_comp_title": "Erster Start & Komponenten",
        "win_comp": "Installiere nach dem Öffnen von DownDone die gewünschten Download-Engines (rclone, aria2, yt-dlp, FFmpeg) unter Einstellungen → Komponenten.",
        "win_fw_title": "Windows Defender Firewall",
        "win_fw": "Wenn die Windows Defender Firewall bei Geräten in der Nähe (LAN), Telefon-QR, FTP oder BitTorrent nachfragt, erlaube den Zugriff in deinem privaten/Heimnetzwerk.",
        "win_upd_title": "Updates & Releases",
        "win_upd": "Signierte automatische Updates sind unter Einstellungen → Updates verfügbar. Alternativ kannst du die neueste Version manuell herunterladen:",
    },
    "fr": {
        "mac_title": "DownDone — Guide d’installation macOS",
        "mac_steps": "Installation",
        "mac_apple_note": "Guide officiel d’Apple :",
        "mac_req_title": "Configuration requise et mises à jour",
        "mac_req": "Nécessite macOS 15 ou plus récent (Apple Silicon ou Intel). Gatekeeper reste activé. Les versions Apple Silicon se mettent à jour automatiquement dans Réglages → Mises à jour. Les versions Intel se mettent à jour manuellement depuis :",
        "win_title": "DownDone — Guide d’installation Windows",
        "win_steps": "Installation",
        "win_comp_title": "Premier lancement et composants",
        "win_comp": "Après l’ouverture de DownDone, installez les moteurs de téléchargement optionnels (rclone, aria2, yt-dlp, FFmpeg) dans Paramètres → Composants.",
        "win_fw_title": "Pare-feu Windows Defender",
        "win_fw": "Si le pare-feu vous invite à autoriser l’accès pour Appareils à proximité (LAN), QR téléphone, FTP ou BitTorrent, autorisez l’accès sur votre réseau privé/domestique.",
        "win_upd_title": "Mises à jour et versions",
        "win_upd": "Les mises à jour automatiques signées sont disponibles dans Paramètres → Mises à jour. Vous pouvez aussi télécharger la dernière version manuellement :",
    },
    "it": {
        "mac_title": "DownDone — Guida all’installazione per macOS",
        "mac_steps": "Installazione",
        "mac_apple_note": "Guida ufficiale di Apple:",
        "mac_req_title": "Requisiti e aggiornamenti",
        "mac_req": "Richiede macOS 15 o successivo (Apple Silicon o Intel). Gatekeeper rimane attivo. Le build per Apple Silicon si aggiornano automaticamente in Impostazioni → Aggiornamenti. Le build Intel si aggiornano manualmente da:",
        "win_title": "DownDone — Guida all’installazione per Windows",
        "win_steps": "Installazione",
        "win_comp_title": "Primo avvio e componenti",
        "win_comp": "Dopo aver avviato DownDone, installa i motori di download opzionali (rclone, aria2, yt-dlp, FFmpeg) in Impostazioni → Componenti.",
        "win_fw_title": "Windows Defender Firewall",
        "win_fw": "Se il firewall chiede conferma quando usi Dispositivi nelle vicinanze (LAN), QR telefono, FTP o BitTorrent, consenti l’accesso sulla rete privata/domestica.",
        "win_upd_title": "Aggiornamenti e versioni",
        "win_upd": "Gli aggiornamenti automatici firmati sono disponibili in Impostazioni → Aggiornamenti. Puoi anche scaricare l’ultima versione manualmente:",
    },
    "nl": {
        "mac_title": "DownDone — Installatiehandleiding voor macOS",
        "mac_steps": "Installatie",
        "mac_apple_note": "Officiële handleiding van Apple:",
        "mac_req_title": "Vereisten en updates",
        "mac_req": "Vereist macOS 15 of nieuwer (Apple Silicon of Intel). Gatekeeper blijft ingeschakeld. Apple Silicon-versies werken automatisch bij via Instellingen → Updates. Intel-versies werk je handmatig bij via:",
        "win_title": "DownDone — Installatiehandleiding voor Windows",
        "win_steps": "Installatie",
        "win_comp_title": "Eerste keer starten en componenten",
        "win_comp": "Installeer na het openen van DownDone optionele downloadengines (rclone, aria2, yt-dlp, FFmpeg) via Instellingen → Componenten.",
        "win_fw_title": "Windows Defender Firewall",
        "win_fw": "Als Windows Defender Firewall om toestemming vraagt bij Apparaten in de buurt (LAN), Telefoon-QR, FTP of BitTorrent, sta dan toegang toe op je privé- of thuisnetwerk.",
        "win_upd_title": "Updates en releases",
        "win_upd": "Ondertekende automatische updates zijn beschikbaar via Instellingen → Updates. Je kunt de nieuwste versie ook handmatig downloaden:",
    },
    "pl": {
        "mac_title": "DownDone — Instrukcja instalacji dla macOS",
        "mac_steps": "Instalacja",
        "mac_apple_note": "Oficjalny poradnik Apple:",
        "mac_req_title": "Wymagania i aktualizacje",
        "mac_req": "Wymaga macOS 15 lub nowszego (Apple Silicon lub Intel). Ochrona Gatekeeper pozostaje włączona. Wersje Apple Silicon aktualizują się automatycznie w Ustawienia → Aktualizacje. Wersje Intel aktualizuj ręcznie na stronie:",
        "win_title": "DownDone — Instrukcja instalacji dla Windows",
        "win_steps": "Instalacja",
        "win_comp_title": "Pierwsze uruchomienie i komponenty",
        "win_comp": "Po uruchomieniu DownDone zainstaluj opcjonalne silniki pobierania (rclone, aria2, yt-dlp, FFmpeg) w sekcji Ustawienia → Komponenty.",
        "win_fw_title": "Zapora Windows Defender",
        "win_fw": "Jeśli zapora zapyta o dostęp podczas korzystania z funkcji Urządzenia w pobliżu (LAN), QR telefonu, FTP lub BitTorrent, zezwól na dostęp w sieci prywatnej/domowej.",
        "win_upd_title": "Aktualizacje i wydania",
        "win_upd": "Podpisane automatyczne aktualizacje są dostępne w Ustawienia → Aktualizacje. Najnowszą wersję możesz też pobrać ręcznie:",
    },
    "pt-BR": {
        "mac_title": "DownDone — Guia de instalação para macOS",
        "mac_steps": "Instalação",
        "mac_apple_note": "Guia oficial da Apple:",
        "mac_req_title": "Requisitos e atualizações",
        "mac_req": "Requer macOS 15 ou posterior (Apple Silicon ou Intel). O Gatekeeper permanece ativado. Versões para Apple Silicon são atualizadas automaticamente em Ajustes → Atualizações. Versões Intel são atualizadas manualmente em:",
        "win_title": "DownDone — Guia de instalação para Windows",
        "win_steps": "Instalação",
        "win_comp_title": "Primeira execução e componentes",
        "win_comp": "Após abrir o DownDone, instale os mecanismos de download opcionais (rclone, aria2, yt-dlp, FFmpeg) em Ajustes → Componentes.",
        "win_fw_title": "Firewall do Windows Defender",
        "win_fw": "Se o firewall solicitar permissão ao usar Dispositivos próximos (LAN), QR do telefone, FTP ou BitTorrent, permita o acesso na sua rede privada/doméstica.",
        "win_upd_title": "Atualizações e versões",
        "win_upd": "Atualizações automáticas assinadas estão disponíveis em Ajustes → Atualizações. Você também pode baixar a versão mais recente manualmente:",
    },
    "tr": {
        "mac_title": "DownDone — macOS Kurulum Kılavuzu",
        "mac_steps": "Kurulum",
        "mac_apple_note": "Resmi Apple kılavuzu:",
        "mac_req_title": "Gereksinimler ve güncellemeler",
        "mac_req": "macOS 15 veya üzerini gerektirir (Apple Silicon veya Intel). Gatekeeper etkin kalır. Apple Silicon sürümleri Ayarlar → Güncellemeler bölümünden otomatik olarak güncellenir. Intel sürümleri şu sayfadan elle güncellenir:",
        "win_title": "DownDone — Windows Kurulum Kılavuzu",
        "win_steps": "Kurulum",
        "win_comp_title": "İlk açılış ve bileşenler",
        "win_comp": "DownDone’u açtıktan sonra isteğe bağlı indirme motorlarını (rclone, aria2, yt-dlp, FFmpeg) Ayarlar → Bileşenler bölümünden yükleyin.",
        "win_fw_title": "Windows Defender Güvenlik Duvarı",
        "win_fw": "Yakındaki Cihazlar (LAN), Telefon QR, FTP veya BitTorrent kullanırken güvenlik duvarı sorarsa özel/ev ağınızda erişime izin verin.",
        "win_upd_title": "Güncellemeler ve sürümler",
        "win_upd": "İmzalı otomatik güncellemeler Ayarlar → Güncellemeler bölümündedir. En son sürümü elle de indirebilirsiniz:",
    },
    "uk": {
        "mac_title": "DownDone — Інструкція зі встановлення на macOS",
        "mac_steps": "Встановлення",
        "mac_apple_note": "Офіційна інструкція Apple:",
        "mac_req_title": "Вимоги та оновлення",
        "mac_req": "Потрібна macOS 15 або новіша (Apple Silicon або Intel). Захист Gatekeeper залишається ввімкненим. Збірки для Apple Silicon оновлюються автоматично в «Параметри → Оновлення». Збірки для Intel оновлюються вручну зі сторінки релізів:",
        "win_title": "DownDone — Інструкція зі встановлення на Windows",
        "win_steps": "Встановлення",
        "win_comp_title": "Перший запуск і компоненти",
        "win_comp": "Після запуску DownDone встановіть потрібні рушії завантаження (rclone, aria2, yt-dlp, FFmpeg) у розділі «Параметри → Компоненти».",
        "win_fw_title": "Брандмауер Захисника Windows",
        "win_fw": "Якщо брандмауер запросить дозвіл під час використання «Пристрої поруч» (LAN), QR-підключення телефона, FTP або BitTorrent, дозвольте доступ у приватній (домашній) мережі.",
        "win_upd_title": "Оновлення та релізи",
        "win_upd": "Підписані автоматичні оновлення доступні в розділі «Параметри → Оновлення». Також актуальну версію можна завантажити вручну:",
    },
    "id": {
        "mac_title": "DownDone — Panduan Pemasangan macOS",
        "mac_steps": "Pemasangan",
        "mac_apple_note": "Panduan resmi Apple:",
        "mac_req_title": "Persyaratan & pembaruan",
        "mac_req": "Memerlukan macOS 15 atau lebih baru (Apple Silicon atau Intel). Gatekeeper tetap aktif. Build Apple Silicon diperbarui otomatis di Pengaturan → Pembaruan. Build Intel diperbarui secara manual dari:",
        "win_title": "DownDone — Panduan Pemasangan Windows",
        "win_steps": "Pemasangan",
        "win_comp_title": "Peluncuran pertama & komponen",
        "win_comp": "Setelah membuka DownDone, pasang mesin unduhan opsional (rclone, aria2, yt-dlp, FFmpeg) melalui Pengaturan → Komponen.",
        "win_fw_title": "Windows Defender Firewall",
        "win_fw": "Jika firewall meminta izin saat menggunakan Perangkat Sekitar (LAN), QR Ponsel, FTP, atau BitTorrent, izinkan akses di jaringan pribadi/rumah Anda.",
        "win_upd_title": "Pembaruan & rilis",
        "win_upd": "Pembaruan otomatis bertanda tangan tersedia di Pengaturan → Pembaruan. Anda juga dapat mengunduh rilis terbaru secara manual dari:",
    },
    "vi": {
        "mac_title": "DownDone — Hướng dẫn cài đặt cho macOS",
        "mac_steps": "Cài đặt",
        "mac_apple_note": "Hướng dẫn chính thức của Apple:",
        "mac_req_title": "Yêu cầu và cập nhật",
        "mac_req": "Yêu cầu macOS 15 trở lên (Apple Silicon hoặc Intel). Gatekeeper vẫn được bật. Bản Apple Silicon tự động cập nhật trong Cài đặt → Cập nhật. Bản Intel được cập nhật thủ công tại:",
        "win_title": "DownDone — Hướng dẫn cài đặt cho Windows",
        "win_steps": "Cài đặt",
        "win_comp_title": "Khởi chạy lần đầu và thành phần",
        "win_comp": "Sau khi mở DownDone, hãy cài đặt các công cụ tải xuống tùy chọn (rclone, aria2, yt-dlp, FFmpeg) trong Cài đặt → Thành phần.",
        "win_fw_title": "Tường lửa Windows Defender",
        "win_fw": "Nếu tường lửa hỏi quyền khi dùng Thiết bị gần đây (LAN), QR điện thoại, FTP hoặc BitTorrent, hãy cho phép truy cập trên mạng riêng/gia đình.",
        "win_upd_title": "Cập nhật và bản phát hành",
        "win_upd": "Bản cập nhật tự động đã ký có trong Cài đặt → Cập nhật. Bạn cũng có thể tải thủ công phiên bản mới nhất tại:",
    },
    "ja": {
        "mac_title": "DownDone — macOS インストールガイド",
        "mac_steps": "インストール手順",
        "mac_apple_note": "Apple 公式ガイド:",
        "mac_req_title": "動作環境とアップデート",
        "mac_req": "macOS 15 以降（Apple Silicon または Intel）が必要です。Gatekeeper は有効のまま維持されます。Apple Silicon 版は「設定 → アップデート」から自動更新できます。Intel 版は以下のページから手動で更新してください:",
        "win_title": "DownDone — Windows インストールガイド",
        "win_steps": "インストール手順",
        "win_comp_title": "初回起動とコンポーネント",
        "win_comp": "DownDone の起動後、「設定 → コンポーネント」から必要なダウンロードエンジン（rclone、aria2、yt-dlp、FFmpeg）をインストールしてください。",
        "win_fw_title": "Windows Defender ファイアウォール",
        "win_fw": "「近くのデバイス」（LAN）、スマートフォン QR、FTP、BitTorrent の利用時にファイアウォールの確認が表示された場合は、プライベート／ホームネットワークでのアクセスを許可してください。",
        "win_upd_title": "アップデートとリリース",
        "win_upd": "署名付きの自動アップデートは「設定 → アップデート」で利用できます。最新版を手動でダウンロードすることもできます:",
    },
    "ko": {
        "mac_title": "DownDone — macOS 설치 안내",
        "mac_steps": "설치 방법",
        "mac_apple_note": "Apple 공식 안내:",
        "mac_req_title": "요구 사항 및 업데이트",
        "mac_req": "macOS 15 이상(Apple Silicon 또는 Intel)이 필요합니다. Gatekeeper는 계속 활성 상태로 유지됩니다. Apple Silicon 빌드는 설정 → 업데이트에서 자동으로 업데이트됩니다. Intel 빌드는 아래 페이지에서 수동으로 업데이트하세요:",
        "win_title": "DownDone — Windows 설치 안내",
        "win_steps": "설치 방법",
        "win_comp_title": "첫 실행 및 구성 요소",
        "win_comp": "DownDone을 실행한 후 설정 → 구성 요소에서 필요한 다운로드 엔진(rclone, aria2, yt-dlp, FFmpeg)을 설치하세요.",
        "win_fw_title": "Windows Defender 방화벽",
        "win_fw": "주변 기기(LAN), 휴대전화 QR, FTP 또는 BitTorrent 사용 시 방화벽 알림이 표시되면 개인/홈 네트워크에서 액세스를 허용하세요.",
        "win_upd_title": "업데이트 및 릴리스",
        "win_upd": "서명된 자동 업데이트는 설정 → 업데이트에서 이용할 수 있습니다. 최신 버전을 수동으로 다운로드할 수도 있습니다:",
    },
}


def clean_site_text(text: str, drop_trailing_link: bool = False) -> str:
    cleaned = text.strip()
    if drop_trailing_link:
        # Remove the trailing Apple screenshot link sentence (e.g. "*See Apple's screenshot*.")
        cleaned = re.sub(r"\s*\*[^*]+\*[.。]?\s*$", "", cleaned).strip()
    cleaned = cleaned.replace("*", "")
    return cleaned


def render_mac(steps: dict, extra: dict) -> str:
    mac1 = clean_site_text(steps["installMac1"])
    mac2 = clean_site_text(steps["installMac2"], drop_trailing_link=True)
    mac3 = clean_site_text(steps["installMac3"])
    title = extra["mac_title"]
    underline = "=" * len(title)
    lines = [
        title,
        underline,
        "",
        extra["mac_steps"],
        "-" * len(extra["mac_steps"]),
        f"1. {mac1}",
        "",
        f"2. {mac2}",
        f"   {extra['mac_apple_note']} {APPLE_GUIDE_URL}",
        "",
        f"3. {mac3}",
        "",
        extra["mac_req_title"],
        "-" * len(extra["mac_req_title"]),
        extra["mac_req"],
        RELEASES_URL,
        "",
    ]
    return "\n".join(lines)


def render_win(steps: dict, extra: dict) -> str:
    win1 = clean_site_text(steps["installWindows1"])
    win2 = clean_site_text(steps["installWindows2"])
    title = extra["win_title"]
    underline = "=" * len(title)
    lines = [
        title,
        underline,
        "",
        extra["win_steps"],
        "-" * len(extra["win_steps"]),
        f"1. {win1}",
        "",
        f"2. {win2}",
        "",
        extra["win_comp_title"],
        "-" * len(extra["win_comp_title"]),
        extra["win_comp"],
        "",
        extra["win_fw_title"],
        "-" * len(extra["win_fw_title"]),
        extra["win_fw"],
        "",
        extra["win_upd_title"],
        "-" * len(extra["win_upd_title"]),
        extra["win_upd"],
        RELEASES_URL,
        "",
    ]
    return "\r\n".join(lines)


def main() -> None:
    site_locales = json.loads(SITE_LOCALES.read_text(encoding="utf-8"))
    MAC_DIR.mkdir(parents=True, exist_ok=True)
    WIN_DIR.mkdir(parents=True, exist_ok=True)

    for code, filename in LANGUAGES:
        steps = EN_STEPS if code == "en" else site_locales[code]
        extra = EXTRA[code]
        mac_content = render_mac(steps, extra)
        win_content = render_win(steps, extra)
        (MAC_DIR / filename).write_bytes(mac_content.encode("utf-8"))
        (WIN_DIR / filename).write_bytes(win_content.encode("utf-8"))

    print(f"Generated {len(LANGUAGES)} macOS guides in {MAC_DIR} and {len(LANGUAGES)} Windows guides in {WIN_DIR}.")


if __name__ == "__main__":
    main()
