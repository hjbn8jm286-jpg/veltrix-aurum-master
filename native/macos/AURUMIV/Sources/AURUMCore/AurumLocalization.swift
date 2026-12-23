import Foundation

/// Centralized 9-language localization table for AURUM IV macOS.
/// English ("en") and Simplified Chinese ("zh-Hans") come directly from call sites;
/// this table provides Traditional Chinese, Japanese, Korean, Italian, French, German, and Spanish.
public enum AurumLocalization {
    /// Order of translations in each array: [zh-Hant, ja, ko, it, fr, de, es]
    private static let table: [String: [String]] = [
        // Navigation & Tabs
        "Chat": ["聊天", "チャット", "채팅", "Chat", "Chat", "Chat", "Chat"],
        "Letters": ["書信", "手紙", "편지", "Lettere", "Lettres", "Briefe", "Cartas"],
        "Memory": ["回憶", "メモリー", "추억", "Ricordi", "Souvenirs", "Erinnerungen", "Recuerdos"],
        "Me": ["我的", "マイページ", "나", "Profilo", "Moi", "Ich", "Yo"],
        "Work": ["工作", "ワーク", "업무", "Lavoro", "Travail", "Arbeit", "Trabajo"],
        "Docs": ["文件", "ドキュメント", "문서", "Documenti", "Documents", "Dokumente", "Documentos"],
        "Tasks": ["任務", "タスク", "작업", "Attività", "Tâches", "Aufgaben", "Tareas"],
        "Meet": ["會議", "ミーティング", "회의", "Riunioni", "Réunions", "Meetings", "Reuniones"],
        "Private space": ["私人空間", "プライベート空間", "프라이빗 공간", "Spazio privato", "Espace privé", "Privater Bereich", "Espacio privado"],
        "Private conversation": ["私人對話", "プライベート会話", "프라이빗 대화", "Conversazione privata", "Conversation privée", "Privates Gespräch", "Conversación privada"],
        "Private letters": ["私人書信", "プライベートな手紙", "프라이빗 편지", "Lettere private", "Lettres privées", "Private Briefe", "Cartas privadas"],
        "Switch space": ["切換空間", "空間を切り替え", "공간 전환", "Cambia spazio", "Changer d'espace", "Bereich wechseln", "Cambiar espacio"],
        "Not paired": ["等待配對", "未ペアリング", "연결 대기 중", "Non associato", "Non associé", "Nicht gekoppelt", "No vinculado"],
        "Sync now": ["立即同步", "今すぐ同期", "지금 동기화", "Sincronizza ora", "Synchroniser", "Jetzt synchronisieren", "Sincronizar ahora"],
        "Lock AURUM IV": ["鎖定 AURUM IV", "AURUM IV をロック", "AURUM IV 잠금", "Blocca AURUM IV", "Verrouiller AURUM IV", "AURUM IV sperren", "Bloquear AURUM IV"],
        "Notice": ["提示", "お知らせ", "알림", "Avviso", "Avis", "Hinweis", "Aviso"],
        "OK": ["好", "OK", "확인", "OK", "OK", "OK", "Aceptar"],

        // Settings & Me
        "Settings": ["設定", "設定", "설정", "Impostazioni", "Réglages", "Einstellungen", "Ajustes"],
        "Language": ["語言", "言語", "언어", "Lingua", "Langue", "Sprache", "Idioma"],
        "Display name": ["顯示名稱", "表示名", "표시 이름", "Nome visualizzato", "Nom d'affichage", "Anzeigename", "Nombre visible"],
        "Connection for two": ["兩人的連結", "ふたりの接続", "두 사람의 연결", "Connessione per due", "Connexion à deux", "Verbindung zu zweit", "Conexión para dos"],
        "Encrypted backup & data sovereignty": ["加密備份與資料主權", "暗号化バックアップとデータ主権", "암호화 백업 및 데이터 주권", "Backup crittografato e sovranità dati", "Sauvegarde chiffrée et souveraineté", "Verschlüsseltes Backup & Datenhoheit", "Copia cifrada y soberanía de datos"],
        "Quiet mode": ["靜謐免打擾模式", "おやすみモード", "방해 금지 모드", "Modalità silenziosa", "Mode silencieux", "Ruhemodus", "Modo silencioso"],
        "Send read receipts (off by default)": ["允許傳送已讀回執（預設關閉）", "開封通知を送信（既定ではオフ）", "읽음 확인 보내기(기본 꺼짐)", "Invia conferme di lettura (disattivo)", "Accusés de lecture (désactivé par défaut)", "Lesebestätigungen senden (standardmäßig aus)", "Enviar confirmaciones de lectura (desactivado)"],
        "High contrast": ["高對比無障礙模式", "ハイコントラスト", "고대비 모드", "Alto contrasto", "Contraste élevé", "Hoher Kontrast", "Alto contraste"],
        "Appearance": ["外觀主題", "外観モード", "화면 테마", "Aspetto", "Apparence", "Erscheinungsbild", "Apariencia"],
        "Enable Touch ID / system password lock (locks on launch, blur, or 5 min idle)": [
            "啟用 Touch ID / 系統密碼應用程式鎖（啟動、失焦或閒置 5 分鐘後鎖定）",
            "Touch ID / パスワードロックを有効化（起動時・非アクティブ・5分放置でロック）",
            "Touch ID / 시스템 암호 잠금 사용(실행, 비활성화 또는 5분 유휴 시 잠금)",
            "Abilita blocco Touch ID / password di sistema (avvio, inattività 5 min)",
            "Activer le verrouillage Touch ID / mot de passe système (5 min d'inactivité)",
            "Touch ID / Systempasswort-Sperre aktivieren (Start, Fokusverlust, 5 Min. Leerlauf)",
            "Activar bloqueo con Touch ID / contraseña del sistema (al iniciar o tras 5 min)"
        ],
        "Lock now": ["立即鎖定", "今すぐロック", "지금 잠금", "Blocca ora", "Verrouiller maintenant", "Jetzt sperren", "Bloquear ahora"],
        "Lock app (⌘L)": ["鎖定應用程式 (⌘L)", "アプリをロック (⌘L)", "앱 잠금 (⌘L)", "Blocca app (⌘L)", "Verrouiller l'app (⌘L)", "App sperren (⌘L)", "Bloquear app (⌘L)"],
        "Remember last mode": ["記住上次模式", "前回のモードを記憶", "마지막 모드 기억", "Ricorda ultima modalità", "Mémoriser le dernier mode", "Letzten Modus merken", "Recordar último modo"],

        // Licenses / MerchantPlanView
        "Licenses": ["購買與授權", "購入とライセンス", "구매 및 라이선스", "Licenze e acquisti", "Licences et achats", "Lizenzen & Kauf", "Licencias y compra"],
        "Get a device code": ["從官網登入並取得授權碼", "公式サイトでデバイスコードを取得", "공식 사이트에서 기기 코드 받기", "Ottieni un codice dispositivo", "Obtenir un code d'appareil", "Gerätecode abrufen", "Obtener código de dispositivo"],
        "Device code": ["裝置授權碼", "デバイスコード", "기기 코드", "Codice dispositivo", "Code d'appareil", "Gerätecode", "Código de dispositivo"],
        "Connect": ["連接帳號", "アカウントを接続", "계정 연결", "Collega", "Connecter", "Verbinden", "Conectar"],
        "Refresh": ["重新整理權益", "更新", "새로고침", "Aggiorna", "Actualiser", "Aktualisieren", "Actualizar"],
        "Plans": ["查看方案", "プランを見る", "플랜 보기", "Piani", "Offres", "Tarife", "Planes"],
        "Forget code": ["移除本機授權碼", "コードを削除", "코드 삭제", "Rimuovi codice", "Oublier le code", "Code entfernen", "Olvidar código"],
        "Plan": ["選擇方案", "プラン", "플랜", "Piano", "Offre", "Tarif", "Plan"],
        "Buy · continue on aurumiv.com": ["立即購買 · 前往官網付款", "購入 · aurumiv.com で続行", "구매 · aurumiv.com에서 계속", "Acquista · continua su aurumiv.com", "Acheter · continuer sur aurumiv.com", "Kaufen · weiter auf aurumiv.com", "Comprar · continuar en aurumiv.com"],
        "Opens the official checkout in your browser.": ["將在瀏覽器開啟 aurumiv.com 官方結帳頁。", "ブラウザで公式チェックアウトを開きます。", "브라우저에서 공식 결제 페이지를 엽니다.", "Apre il checkout ufficiale nel browser.", "Ouvre le paiement officiel dans votre navigateur.", "Öffnet den offiziellen Checkout im Browser.", "Abre el pago oficial en tu navegador."],
        "Check the code.": ["請檢查授權碼。", "コードを確認してください。", "코드를 확인해 주세요.", "Controlla il codice.", "Vérifiez le code.", "Bitte prüfen Sie den Code.", "Comprueba el código."],
        "Authorization failed. Get a new code.": ["授權未通過，請重新取得授權碼。", "認証に失敗しました。新しいコードを取得してください。", "인증에 실패했습니다. 새 코드를 발급받으세요.", "Autorizzazione fallita. Ottieni un nuovo codice.", "Échec de l'autorisation. Obtenez un nouveau code.", "Autorisierung fehlgeschlagen. Neuen Code abrufen.", "Error de autorización. Obtén un código nuevo."],
        "Can't save in Keychain.": ["無法存入鑰匙圈。", "キーチェーンに保存できません。", "키체인에 저장할 수 없습니다.", "Impossibile salvare nel Portachiavi.", "Impossible d'enregistrer dans le Trousseau.", "Speichern im Schlüsselbund fehlgeschlagen.", "No se pudo guardar en el Llavero."],
        "Could not refresh. Try again.": ["重新整理失敗，請稍後再試。", "更新できませんでした。もう一度お試しください。", "새로고침하지 못했습니다. 다시 시도해 주세요.", "Impossibile aggiornare. Riprova.", "Impossible d'actualiser. Réessayez.", "Aktualisierung fehlgeschlagen. Bitte erneut versuchen.", "No se pudo actualizar. Inténtalo de nuevo."],
        "Keychain error": ["鑰匙圈操作失敗", "キーチェーンエラー", "키체인 오류", "Errore Portachiavi", "Erreur Trousseau", "Schlüsselbundfehler", "Error del Llavero"],

        // Memory & Calls & Diagnostics
        "Write a few words or add a photo to keep the moments worth remembering.": [
            "寫下幾句話或放上一張照片，把值得記住的時刻留在這裡。",
            "短い言葉や写真を残して、大切な瞬間をここにとどめましょう。",
            "짧은 글이나 사진을 남겨 기억하고 싶은 순간을 이곳에 간직하세요.",
            "Scrivi qualche parola o aggiungi una foto per custodire i momenti che contano.",
            "Écrivez quelques mots ou ajoutez une photo pour garder vos moments précieux.",
            "Schreiben Sie ein paar Worte oder fügen Sie ein Foto hinzu, um wichtige Momente festzuhalten.",
            "Escribe unas palabras o añade una foto para guardar los momentos que importan."
        ],
        "Memories that belong only to the two of you": [
            "只屬於你們兩個人的回憶",
            "ふたりだけのメモリー",
            "두 사람만의 추억",
            "Ricordi che appartengono solo a voi due",
            "Des souvenirs qui n'appartiennent qu'à vous deux",
            "Erinnerungen, die nur euch beiden gehören",
            "Recuerdos que solo os pertenecen a vosotros dos"
        ],
        "Constellation · binary star": ["星座 · 雙星", "星座 · 連星", "별자리 · 쌍성", "Costellazione · stella binaria", "Constellation · étoile binaire", "Sternbild · Doppelstern", "Constelación · estrella binaria"],
        "Waiting for the other person": ["等待對方連線", "相手の接続を待っています", "상대방 연결 대기 중", "In attesa dell'altra persona", "En attente de l'autre personne", "Warten auf die andere Person", "Esperando a la otra persona"],
        "Another device": ["另一台裝置", "別のデバイス", "다른 기기", "Un altro dispositivo", "Un autre appareil", "Ein anderes Gerät", "Otro dispositivo"],
        "Space closed": ["已關閉目前空間", "空間を閉じました", "현재 공간이 닫혔습니다", "Spazio chiuso", "Espace fermé", "Bereich geschlossen", "Espacio cerrado"],
        "Space isolation check failed. Pause and review diagnostics.": [
            "空間隔離檢查異常，請先暫停使用並檢視診斷。",
            "空間分離チェックに失敗しました。診断を確認してください。",
            "공간 격리 검사에 실패했습니다. 진단을 확인해 주세요.",
            "Controllo isolamento fallito. Verifica la diagnostica.",
            "Échec du contrôle d'isolation. Vérifiez le diagnostic.",
            "Isolationsprüfung fehlgeschlagen. Diagnose prüfen.",
            "Falló la comprobación de aislamiento. Revisa el diagnóstico."
        ],
        "Separate sending and receiving keys · end-to-end encryption not independently verified": [
            "收發金鑰已分離 · 端對端加密尚未獨立驗證",
            "送受信キー分離済み・E2E暗号化は独立検証未実施",
            "송수신 키 분리됨 · 종단간 암호화 독립 검증 미완료",
            "Chiavi invio/ricezione separate · E2EE non verificata in modo indipendente",
            "Clés d'envoi/réception séparées · chiffrement E2E non audité",
            "Getrennte Sende-/Empfangsschlüssel · E2EE nicht unabhängig geprüft",
            "Claves separadas · cifrado E2E sin verificación independiente"
        ],
        "Legacy call mode · shared sending and receiving key. Avoid sensitive content.": [
            "舊版通話模式 · 未分離收發金鑰，請勿傳輸敏感資訊。",
            "旧通話モード・送受信キー共有のため機密情報の送信は控えてください。",
            "구버전 통화 모드 · 송수신 키 공유 중, 민감한 내용은 피하세요.",
            "Modalità chiamata legacy · chiave condivisa. Evita contenuti sensibili.",
            "Mode d'appel hérité · clé partagée. Évitez les contenus sensibles.",
            "Legacy-Anrufmodus · geteilter Schlüssel. Sensible Inhalte vermeiden.",
            "Modo de llamada heredado · clave compartida. Evita contenido sensible."
        ],
        "This probe checks the local AURUM service only. Verify remote execution separately.": [
            "本機探測只驗證 AURUM 服務回應，遠端執行需另行驗證。",
            "このプローブはローカルの AURUM サービスのみを検証します。",
            "이 진단은 로컬 AURUM 서비스 응답만 확인합니다.",
            "Questo controllo verifica solo il servizio AURUM locale.",
            "Cette sonde vérifie uniquement le service AURUM local.",
            "Diese Prüfung testet nur den lokalen AURUM-Dienst.",
            "Esta sonda solo comprueba el servicio local de AURUM."
        ]
    ]

    public static func translate(english: String, chinese: String, to language: AurumLanguage) -> String {
        let index: Int
        switch language {
        case .en: return english
        case .zhHans: return chinese
        case .zhHant: index = 0
        case .ja: index = 1
        case .ko: index = 2
        case .it: index = 3
        case .fr: index = 4
        case .de: index = 5
        case .es: index = 6
        }
        if let row = table[english], index < row.count {
            return row[index]
        }
        return language == .zhHant ? chinese : english
    }
}
