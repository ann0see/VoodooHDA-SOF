# Değişiklik günlüğü

[English](CHANGELOG.md) | **Türkçe**

## 3.6.9-sof5 (2026-12-03), deneysel

Son derlemeyle HP ProBook 440 G9'da test edildi:
- profil subsystem ile eşleşiyor,
- firmware ABI kontrolü geçiyor,
- topoloji eksiksiz yükleniyor,
- `tools/sof-test/stress.sh` 179 kayıtta hiç hata vermedi, bekçi/donma/IPC-timeout sayaçları hiç artmadı. Bu araç artık kontrol edemediği durumda OK demiyor.

Katalog, eşleştirme, NHLT ve yaşam döngüsü kodu ayrıca 122 kullanıcı alanı testiyle sınanıyor. İkinci bir laptop henüz test edilmedi.

### Değişenler (çoklu cihaz altyapısı, plan v2 PR-01…07)
- **Profil kataloğu** `sof/profiles.json`: firmware, topolojiler ve cihazlar artık kod değil, veri. Sürücü açılışta PCI kimliğine göre doğrulanmış tek bir profil seçer ve sonradan değiştirmez. Eşleşen profil yoksa ya da eşleşme belirsizse SOF kapalı kalır. Firmware, topoloji işlemleri, kontroller ve kayıt biçimi bu profilden gelir. `candidate` durumundaki bir profil yalnızca `-voodoosofcandidate` ile kullanılır. `SofHealth`, Profile, ProfileStatus, Platform, Firmware ve Topology alanlarını gösterir.
- Sabit replay numaraları kalktı. Topoloji artık isimli işlemlere (`init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`) ve kontrollere (`switch`, `volume`) bölünüyor. HP ProBook 440 G9 için bunlar eskisiyle tam olarak aynı: #0-19, #20, #21, #22, #23, #24-31 ve #9/#10. Üretilen mesaj tablosu da eskisiyle bayt bayt aynı.
- `sof/profile_tool.py` kataloğu derleme sırasında kontrol eder ve tabloları üretir. Kontrol ettikleri: referanslar, IPC3 komut kelimeleri ve boyutları, işlem yapıları, teardown'ın init'e uyumu, aynı firmware/topoloji içeriğinin tekrarı, belirsiz PCI eşleşmeleri ve SHA-256. IPC4 ile desteklenmeyen kayıt biçimlerini reddeder. Her firmware dosyası bir kez gömülür. `build-info` kataloğu, profilleri, firmware'leri ve topolojileri listeler. `tests/test-profile-tool.sh` (46 test) referans profili bir golden dosyaya sabitler ve eski numaralarla bağımsız olarak karşılaştırır.
- Kayıt biçiminin tek kaynağı var (`SOF_DMIC_*`). Frame boyutu bundan türetilir ve derleme sırasında kontrol edilir.

### Değişenler (plan v2 PR-09/10, bölüm 15-23)
- **Katalog şeması 2:** Yeni alanlar:
  - platformlar: backend, aday PCI kimlikleri, ring/period dahil kayıt modları, izinli quirk'ler
  - firmware'in sürüm ve ABI'si (dosyanın manifestiyle karşılaştırılır)
  - isteğe bağlı subsystem ve revizyon içeren eşleşme kuralları
  - her profil için NHLT imzası ve test edilen özellikler
  - `unsupported` listesi (Meteor/Arrow/Lunar Lake; nedeni açılış log'unda yazar)

  Kaynak kimlikleri de kontrol ediliyor: her connect, kontrol, trigger ve free init'in oluşturduğu bir şeyi göstermeli, teardown da hepsini tam bir kez serbest bırakmalı.
- **Davranış değişikliği:** HP ProBook 440 G9 profili artık subsystem'iyle (`103c:8977`) eşleşiyor. Diğer Alder Lake-P laptoplar (`51C8`) aynı veriyi `candidate` profil olarak alıyor. Bu profil yalnızca `-voodoosofcandidate` ile kullanılıyor.
- Sürücü:
  - FW_READY'de firmware ABI'sini kontrol ediyor.
  - Yarım oluşturulmuş bir topolojiyi yalnızca oluşturulduğu kadar serbest bırakıyor.
  - `SofMatch` yayınlıyor: SOF'un neden kullanıldığı ya da kullanılmadığı, SOF kapalı kalsa bile.
  - `SofHealth`'e yeni alanlar ekledi: Backend, FirmwareABI, CaptureFormat, MatchState, SchemaVersion, RecoveryAttempts.
- Yaşam döngüsünün sırası ve geri alma adımları `tranc/VoodooHDASofLogic.h` dosyasında: topoloji init/teardown, kayıt başlatma/durdurma, bekçi kararları, kural eşleştirme. Bunu hem sürücü hem de `tests/test-sof-logic.sh` (30 mock test) kullanıyor.
- `nhlt_parse.py` yeniden yazıldı:
  - sınır kontrollü, sürümlü JSON çıktısı
  - normalleştirilmiş DMIC imzası ve `--diff`
  - yeni tabloları artık her uç noktada bir bayt kayarak okumuyor
  - `tests/test-nhlt.sh` (20 test)
- `profile_tool.py`:
  - `compare`: başka bir laptoptan gelen kaydı katalogla karşılaştırır, sonuç her zaman `CANDIDATE_NOT_VALIDATED` olur
  - `matrix`: README'deki destek tablosunu üretir
  - `manifest`
  - `SOF_PROFILES=... ./build-kext.sh` yalnızca o profilleri içeren bir kext derler
  - kext kendi manifestini Info.plist'te taşır (`VoodooSofCatalog`); CI bunu katalogla karşılaştırır
  - 72 katalog testi
- [ADDING-HARDWARE.tr.md](ADDING-HARDWARE.tr.md): laptop sahiplerinin yapacakları (nesil, aday profil, Linux verisi, issue, test) ve bir profilin nasıl yazılıp kontrol edildiği ve `reference-tested` olduğu.
- Belgeler:
  - [ARCHITECTURE.tr.md](ARCHITECTURE.tr.md): tasarım, eşleştirme, durumlar, değişmezler, ADR'ler
  - desteklenen donanım tablosu
  - "başka laptop" issue şablonu tam olarak eşleştirme için gereken verileri istiyor
  - pull request şablonu

### Düzeltilenler
- Bekçi: donan bir kayıt 10 sn'lik bekleme süresi içinde bildirilirse istek düşüyordu. Motor donmayı her kayıt döneminde yalnızca bir kez bildirdiği için mikrofon sessiz kalabiliyordu. Yeniden başlatma artık bekleme süresinin sonuna erteleniyor (açılış başına yine en fazla 5 kez).
- `tools/sof-test/stress.sh`, kontrol edemediği durumlarda OK diyebiliyordu. Artık şunlar da sorun sayılıyor: okunamayan kernel log'u, başarısız `sofctl` çağrıları, okunamayan SofHealth sayaçları, kaybolan sonuçlar ve artan watchdog/stall/IPC-timeout sayaçları.

## 3.6.9-sof4 (2026-12-02), deneysel

HP ProBook 440 G9'da test edildi: bekçi donan bir kaydı 0,8 sn'de, IPC hatasını 0,2 sn'de geri getirdi; 179 kayıtlık stres testinde hata da yanlış bekçi tetiklemesi de olmadı. Yakın ses kapısı yeni: sentetik sinyallerle denendi ve varsayılan olarak kapalı. Kurulum script'inin KDK'sız yolu sahte ortam testleriyle sınanıyor.

### Eklenenler
- "Dahili Mikrofon (Gürültü Azaltma)" için **yakın ses kapısı**: RNNoise'tan sonra çalışan bir aşağı yönlü genişletici (downward expander). Eşiğin (−20…−70 dBFS, blok RMS) altındaki konuşma 1:3 oranında, en fazla −30 dB kısılır. 250 ms bekleme süresi kelime sonlarını kesmez. Mikrofona yakın kendi sesiniz olduğu gibi geçer. Varsayılan olarak kapalı. Registry: `SofNearGate` (0 = kapalı, N = −N dBFS) ve `SofSpeechLevel` (son konuşma tepe seviyesi, −M dBFS).
- SofMicBar: yanında canlı konuşma seviyesi gösteren "Uzaktaki sesleri kıs" kaydırıcısı.

### Düzeltilenler
- `install/install-kext.sh`, macOS sürümüne uyan bir KDK olmayan Mac'lerde her kurulumu geri alıyordu. Bu durumda `kmutil install --update-all` "Missing Developer Kit" hatasıyla (çıkış 71) duruyor, oysa kext'e izin verilince macOS yardımcı koleksiyonu kendisi yeniden oluşturuyor. Artık bu durum da onay isteği gibi onay bekleme durumuna geçer (çıkış 2). `--finish`, koleksiyonun kurulumdan sonra yeniden oluşturulduğunu kontrol eder. Geri alma da artık bu yüzden başarısız olmuyor. kmutil log dosyasının adı yeniden rastgele.

### Eklenenler (stabilite)
- **Bekçi:** kayıt sırasında konum 500 ms donarsa ya da biri kayıt yaparken IPC bozulursa, sürücü DMIC akışını kendi iş kuyruğunda kendiliğinden yeniden başlatır: önce yalnızca akışı, gerekirse bütün DSP'yi (açılış başına en fazla 5 kez, 10 sn arayla). Motorlar zaman damgalarını yeniden ayarlar ve gürültü azaltma sıfırdan başlar; kayıt, uygulama onu yeniden başlatana kadar sessiz kalmak yerine devam eder.
- **Sağlık sayaçları:** VoodooHDA cihazında `SofHealth` (durum, açılış süresi, IPC zaman aşımları/hataları, D0i3 giriş/çıkışları, kayıt başlangıçları, kurtarmalar, donmalar, bekçi yeniden başlatmaları, son hata); `sofctl status` yazdırır.
- `tools/sof-test/stress.sh`: birkaç dakikalık açma/kapama, aynı anda, iç içe ve soğuk başlangıçlı kayıtlar, sessize alma/gürültü azaltma değişiklikleri ve D0i3 döngüleri, ardından kernel log kontrolü. `sofctl test stall|ipc` hata enjekte eder (yalnızca `-voodoosofdbg` ile).

### Değişenler (shell script'leri, bir denetimden sonra)
- `install/install-kext.sh`: kurulum kilidi (ikinci çalıştırma durur), yer değiştirmenin ortasında çökme veya elektrik kesintisi için günlük + `--recover`, yedeğe göre doğrulanan ve başarısızlığı dürüstçe bildiren geri alma (çıkış kodu 3), benzersiz klasörde yedek ve ev klasörünün dizin servisinden alınması (`eval` yok), kaynağın daha sıkı kontrolü (plist, Mach-O x86_64, imza, sembolik bağlantı yok), 755/644 izinler ve yalnızca karantina işaretinin kaldırılması, `--dry-run`, `--help` ve belgelenmiş çıkış kodları. Onay durumu yalnızca açık onay mesajlarında devreye giriyor.
- `install/install-sofmicbar.sh`: aynı yapı (kontroller, hazırlık kopyası, doğrulanan yer değiştirme, geri alma, kilit); yalnızca çalıştıran kullanıcının kopyasını kapatıyor ve uygulamayı o kullanıcı olarak başlatıyor; `SofMicBar.zip` içinde yanındaki uygulamayı buluyor; `--no-launch`.
- `sof/linux-capture/sof-trace.sh`: artık kernel log'unu silmiyor, değiştirdiği hata ayıklama ayarlarını aynen geri koyuyor (Ctrl-C'de de), kendisinin yazmadığı modprobe dosyasının üzerine yazmıyor, kaydı doğruluyor (48 kHz/2 kanal/16 bit), bir `MANIFEST.txt` yazıyor ve kayıt `PARTIAL` ise 2 ile çıkıyor; `--pci`, `--dmic`, `--no-audio`, `status`.
- `build-kext.sh`: bir şey silmeden önce araçları ve girdileri kontrol ediyor, kontrol ettiği SOF verisinin özel bir kopyasını gömüyor, `ipc-replay.json` dosyasını sürücünün sabit numaralarına göre doğruluyor, `codesign`/`nm` hatalarında duruyor ve `build/VoodooHDA.kext` dosyasını yalnızca tamamen doğrulanmış bir kext ile değiştiriyor. Ürettiği kext öncekiyle bayt bayt aynı.
- SofMicBar, test aracı ve ikon build script'leri geçici bir klasörde derliyor ve çıktıyı yalnızca doğrulanınca değiştiriyor; test araçları da diğerleri gibi x86_64 derleniyor.
- CI: her script için `bash -n` ve ShellCheck, iki kurulum script'i (macOS `/bin/bash` 3.2) ve Linux kayıt script'i için izole testler, sürüm düzeninde zipler ve SHA-256 listesi.

### Değişenler (ikinci denetim)
- `install/install-kext.sh`: `--recover` açıklayamadığı bir kext'i asla silmiyor (önceden journal'sız bir kilit, kurulu kext'in silinmesine yol açıyordu); belirsiz durumlarda 3 ile duruyor ve her dosyayı yerinde bırakıyor. Journal sürümlü ve ilk isim değişikliğinden önce diske yazılmış olmalı. Onay gerçek bir bekleme durumu: önceki kext `--finish` (veya `--recover`) çalışana kadar saklanıyor. Kurtarma kilidi atomik alıyor (pid + süreç başlangıç zamanı), hedef yalnızca kilit alındıktan sonra inceleniyor, geri alma koleksiyonu yalnızca dosyalar doğrulandıktan sonra yeniden oluşturuyor ve kurtarmada kullanılan yedek `/Library/Application Support/VoodooHDA-SOF/backups` içinde (yalnızca root), bir kopyası `~/VoodooHDA-backup` içinde. 41 test.
- `install/install-sofmicbar.sh`: çökme sonrası `--recover`, doğrulanamazsa 3 ile çıkan doğrulanmış geri yükleme. 16 test.
- `sof-trace.sh`: dynamic debug callsite bazında geri konuyor (zaten açık olanlar açık kalıyor), geri yükleme başarısızsa kayıt `PARTIAL` oluyor, firmware kopyalama/açma hataları yakalanıyor, PipeWire kullanıcının yazabildiği bir klasöre kaydediyor, WAV kontrolü PCM verisini okuyor, bir kilit iki collect'in aynı anda çalışmasını engelliyor. 22 test.
- `build-kext.sh`: tekrar sözleşmesi (32 türün hepsi, komut kelimeleri, yamalanan boyutlar) kendi testleriyle `sof/replay_tool.py` içinde; yayınlama önceki kext'i çalışma klasörünün dışında tutuyor ve başarısızlıkta geri koyuyor; `build/VoodooHDA.kext.build-info` SDK, clang ve hash'leri kaydediyor. Uygulama, test aracı ve ikon derlemeleri de aynı şekilde yayınlıyor.

## 3.6.9-sof3 (2026-11-30), deneysel

HP ProBook 440 G9'da test edildi: yeniden başlatma yine yaklaşık 24 sn sürüyor (d17 test sürümü 86 sn sürüyordu) ve denetleyici resetten ilk denemede çıkıyor.

### Düzeltilenler
- **Kurulum talimatı:** README, OpenCore ile enjeksiyonu olağan yol olarak gösteriyordu. OpenCore, macOS 11 ve sonrasında VoodooHDA'yı enjekte edemez (`OC: Prelinked injection VoodooHDA.kext - Invalid Parameter`), çünkü IOAudioFamily açılış kernel koleksiyonunda değil, sistem kernel koleksiyonundadır. Kext `/Library/Extensions` içine kurulmalıdır. `install/install-kext.sh` artık sürüm zipleri için kext yolunu da alıyor.
- Sıcak yeniden başlatmadan sonra denetleyici bazen resetten çıkamıyordu (hiç ses aygıtı yok). Reset artık önce D0i3'ten çıkıyor, sırasında saat geçitlemesini kapatıyor ve takılan reseti yeniden deniyor.
- DSP, yeniden başlatma ve kapatmada kapatılıyor (yalnızca register'larla).
- Açılışta core 0 hâlâ açıksa (panik, zorla kapatma) vazgeçmek yerine önce sıfırlanıyor.
- DSP yanıt vermeyi keserse IPC durduruluyor ve bir sonraki kayıt başlangıcında DSP yeniden başlatılıyor (açılış başına en fazla 3 kez).
- Gürültü azaltmalı cihaz uzun okumaları da işliyor; geç kalan bir konum kontrolünde tampon tur zaman damgaları kaybolmuyor.

### Değişenler
- `install/install-kext.sh` daha güvenli: yedeği dosya dosya doğruluyor, yeni kext'i aynı diskte hazırlayıp isim değiştirerek yerine koyuyor ve `kmutil` başarısız olursa ya da işlem yarıda kesilirse kendiliğinden geri alıyor. Yanındaki kext'i de buluyor, bu yüzden artık sürüm ziplerinde de var.
- `install/install-sofmicbar.sh`, `SofMicBar.zip` için uygulama yolunu alıyor.

## 3.6.9-sof2 (2026-11-28), deneysel

### Düzeltilenler
- **Bazı soğuk açılışlarda DSP açılmıyordu** (`ROM halted`, `ROM_STATUS 80000003`): ROM firmware'i yüklerken DEVC (0x78) bit 11 NSNPEN açık olmalı. Kext, firmware/BIOS'un orada bıraktığı değeri geri koyuyordu. Test makinesinde bu değer 1'den 0'a değişti ve mikrofon kayboldu. NSNPEN artık açılış süresince her durumda açılıyor. Bu olduğunda log'da `note: firmware left DEVC NSNPEN=0` satırı çıkar.
- **Gürültü azaltmalı cihaz bazı uygulamalarda duraklıyor ve cızırdıyordu** (Brave'de Google Meet'te görüldü): tarayıcılar ses IO'sunu sık sık yeniden başlatıyor veya tamponun aynı kısmını iki kez okuyor. NR motoru bunu sıçrama sanıp RNNoise'u sıfırlıyor ve kısa bir sessizlik ekliyordu. Artık her okuma DMA yazma konumuna göre değerlendiriliyor. Tekrarlanan okumalar zaten işlenmiş sesi alıyor, küçük boşluklar da işleniyor ve yalnızca gerçekten büyük bir sıçramada ileri atlanıyor (ön beslemeyle, sıfırlamadan). Durdurma log'u atlama ve tekrar okuma sayılarını gösterir.

### Değişenler
- ROM durursa firmware yüklemesi en fazla 3 kez yeniden deneniyor.
- Kod yükleyici ve ICCMAX DMA tamponları 4 GB altında ayrılıyor.

## 3.6.9-sof1 (2026-11-25), deneysel

Intel SOF DMIC desteğinin ilk herkese açık sürümü. VoodooHDA Release368 tabanlıdır. Yalnızca macOS Tahoe 26.7 çalışan bir HP ProBook 440 G9 (Alder Lake-P, 8086:51C8) üzerinde test edildi.

### Eklenenler
- **SOF DSP açılışı** VoodooHDA'dan, `-voodoosof` ile açılıyor. Core 0'ı açıp ROM init'i çalıştırır, sonra imzalı firmware'i (sof-bin v2.2 `sof-adl.ri`) HDA kod yükleyici DMA'sı üzerinden yükler ve `FW_READY` (IPC3) mesajını bekler. Sıra, Linux SOF Intel sürücüsünden uyarlandı. Her şey yoklamayla (polling) yapılır, VoodooHDA'nın kesme yoluna dokunulmaz.
- **DMIC hattı**, Linux'un `sof-hda-generic-2ch.tplg` için gönderdiği IPC3 mesajları tekrar oynatılarak kurulur.
- **"Internal Microphone" (Dahili Mikrofon)**: 48 kHz, 2 kanal, 16 bit bir CoreAudio giriş cihazı. Örnekleri doğrudan DMIC host DMA halkasından alır.
- **Giriş seviyesi ve sessize alma**: Sistem Ayarları kaydırıcısı (−50…+20 dB) DSP'nin ses seviyesi bileşenini, sessize alma ise DSP anahtarını kullanır.
- **"Internal Microphone (Noise Reduction)" (Dahili Mikrofon (Gürültü Azaltma))**: aynı akış üzerinde ikinci bir cihaz. 90 Hz yüksek geçiren filtre, RNNoise v0.1.1 (çekirdekte çalışır) ve −1 dBFS limiter uygular. Gücü canlı olarak değiştirilebilir (%0–100). İki cihaz aynı anda kullanılabilir.
- **SofMicBar** menü çubuğu uygulaması: gürültü azaltma gücü kaydırıcısı, sessize alma düğmesi, her uygulamada çalışan ⌃⌥M kısayolu, açılışta başlatma ve Türkçe/İngilizce arayüz.
- **Boşta güç tasarrufu**: son kayıt bittikten 5 sn sonra DSP D0i3 uyku moduna geçer, yaklaşık 7 ms'de uyanır.
- **Açılış parametreleri**: `voodoosofnr=0|1|2`, `voodoosofpm=0`, `-voodoosofdbg`, `voodoosofstep=1..4`.
- **Derleme**: `build-kext.sh` yalnızca Command Line Tools ile derler. `SOF_LANG=tr` Türkçe cihaz adları verir.
- **Araçlar**: `sof/linux-capture/` başka bir laptop için IPC sırasını Linux'ta kaydeder. `tools/sof-test/` (`rec`, `sofctl`) test içindir.

### Bilinen sorunlar
- Uyku/uyanma test edilmedi ve S3 sonrasında DSP yeniden yüklenmiyor.
- Soğuk başlangıçta kaydın ilk ~15–70 ms'si sessiz gelir.
- Yalnızca PCI kimliği 0x51C8 ve 2 kanallı DMIC topolojisi destekleniyor.
