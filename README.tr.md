# VoodooHDA + Intel SOF DMIC (deneysel)

<p align="center"><img src="docs/logo.svg" width="160" alt="VoodooHDA SOF logosu: elinde mikrofon tutan bir vudu bebeği"></p>

[English](README.md) | **Türkçe**

Bu [VoodooHDA](https://github.com/CloverHackyColor/VoodooHDA) fork'u, **yeni Intel laptopların dahili dijital mikrofonunu (DMIC)** macOS'ta (Hackintosh) çalıştırır.

Alder Lake ve diğer yeni Intel laptoplarda dahili mikrofonlar HDA ses kodeğine bağlı değildir. Ses DSP'sinin (Intel cAVS / Sound Open Firmware) arkasındadırlar. AppleALC ve normal VoodooHDA onları göremez, bu yüzden macOS'ta dahili mikrofon hiç yokmuş gibi görünür. Bu fork, Intel'in SOF firmware'ini VoodooHDA'nın içinden DSP üzerinde başlatır, DMIC hattını Linux'un yaptığı şekilde kurar ve mikrofonu normal bir CoreAudio giriş cihazı olarak yayınlar.

> **Durum: deneysel.** Tek bir makinede geliştirildi ve test edildi: **HP ProBook 440 G9 (Alder Lake-P, PCI 8086:51C8), macOS Tahoe 26.7**. Bu makinede Linux'takiyle aynı kalitede kayıt alıyor. Başka hiçbir şey test edilmedi. Bu bir çekirdek eklentisi (kext) olduğu için bir hata kernel panic'e yol açabilir. Geri dönebileceğiniz çalışan bir EFI/kext saklayın.

## Özellikler

- **Internal Microphone (Dahili Mikrofon)**: DMIC çifti, 48 kHz, 2 kanal, 16 bit. Sistem Ayarları'ndaki giriş seviyesi kaydırıcısı (−50…+20 dB, DSP kazancı) ve sessize alma çalışır.
- **Internal Microphone (Noise Reduction) / Dahili Mikrofon (Gürültü Azaltma)**: aynı akış üzerinde ikinci bir giriş cihazı. Sırasıyla 90 Hz yüksek geçiren filtre, [RNNoise](https://github.com/xiph/rnnoise) (çekirdekte çalışır, tek çekirdeğin yaklaşık %1–2'si) ve −1 dBFS limiter uygular. İki cihaz aynı anda kullanılabilir. Seviye ve sessize alma ikisinde eşli kalır. RNNoise'tan sonra isteğe bağlı bir **yakın ses kapısı**, eşiğin altında kalan konuşmayı (örneğin odanın öbür ucunda konuşanları) kısar; mikrofona yakın kendi sesiniz olduğu gibi geçer.
- **SofMicBar**: canlı bir gürültü azaltma gücü kaydırıcısı (%0–100), eşiği kendi sesinizin hemen altına ayarlayabilmeniz için o anki konuşma seviyenizi gösteren "Uzaktaki sesleri kıs" kaydırıcısı ve sessize alma düğmesi olan menü çubuğu uygulaması (macOS'ta girişi sessize alma düğmesi yoktur). **⌃⌥M** (Control-Option-M) kısayolu her uygulamada mikrofonu sessize alır ve açar. Bu kısayol menüden kapatılabilir. Oturum açılışında başlayabilir.
- **Boşta güç tasarrufu**: son kayıt bittikten 5 sn sonra DSP D0i3 uyku moduna geçer. Bir uygulama kayda başlayınca yaklaşık 7 ms'de uyanır.
- **Kendi kendini iyileştirme**: bir uygulama kayıt yaparken mikrofon ses vermeyi keserse (kayıt konumu 500 ms donarsa) ya da DSP yanıt vermeyi bırakırsa, sürücü akışı kendiliğinden yeniden başlatır. Önce yalnızca akışı yeniden başlatır, bu olmazsa DSP'yi baştan açar. Uygulama, yeniden başlatılana kadar sessizlik almak yerine kısa bir kesintiden sonra kayda devam eder. Bu, açılış başına en fazla 5 kez ve 10 sn arayla olur.
- **Sağlam yeniden başlatma**: DSP yeniden başlatma ve kapatmada kapatılır. Sıcak yeniden başlatma, panik veya zorla kapatma sonrası kötü durumda kalmış bir denetleyici, firmware açılmadan önce sıfırlanır.
- **Sağlık sayaçları**: `sofctl status` (veya `ioreg -l -w0 | grep SofHealth`) sürücünün durumunu, açılış süresini, IPC zaman aşımlarını, D0i3 giriş ve çıkışlarını, kurtarmaları, bekçi yeniden başlatmalarını ve son hatayı gösterir. Bkz. [Çalıştığını kontrol etmek](#çalıştığını-kontrol-etmek).
- VoodooHDA'nın mevcut özellikleri (HDA kodek, hoparlör, kulaklık, jak mikrofonu) değişmedi. `-voodoosof` açılış parametresi olmadan SOF kodunun hiçbiri çalışmaz.

## Desteklenmeyenler / bilinen sorunlar

- **Uyku/uyanma test edilmedi.** Test makinesi uyku kapalı çalışıyor. S3 uykusundan sonra DSP'nin büyük ihtimalle firmware'i yeniden yüklemesi gerekir. Bu henüz yazılmadı.
- **Başka laptoplar**: DMIC ayarları, test makinesinde Linux'tan alınan bir kayıttan tekrar oynatılıyor. Bkz. [Başka bir laptop için yardım](#başka-bir-laptop-için-yardım). Meteor Lake ve sonrası desteklenmiyor (bkz. [Hangi Intel nesilleri](#hangi-intel-nesilleri)).
- Soğuk başlangıçta kaydın ilk ~15–70 ms'si DMIC ısınırken sessiz gelir.
- `tranc/` içindeki Xcode projeleri güncellenmedi. `build-kext.sh` ile derleyin.

## Gereksinimler

- cAVS DSP'si açık bir Intel HDA denetleyicisi ve `sof/profiles.json` içinde eşleşen bir profil (bkz. [Desteklenen donanım](#desteklenen-donanım)). Eşleşen profil yoksa SOF kapalı kalır ve VoodooHDA her zamanki gibi çalışır. Nedenini `ioreg -l -w0 | grep SofMatch` gösterir.
- DSP'yi görünür bırakan bir firmware/BIOS. Makinenizde Linux ses için `snd_sof_pci_intel_tgl` kullanıyorsa DSP görünür demektir.
- Derlemek için Xcode Command Line Tools (`xcode-select --install`). Xcode'un kendisi gerekmez.

## Desteklenen donanım

`sof/profiles.json` dosyasından üretilmiştir (`python3 -I sof/profile_tool.py matrix sof/profiles.json tranc/VoodooHDASof.h`):

| Device | PCI / subsystem | Status | Firmware (ABI) | macOS | capture | noise reduction | mute volume | two inputs | long capture | d0i3 | sleep wake | noise gate |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Other Alder Lake-P laptops (2-ch DMIC) | 8086:51c8 | candidate | 2.2.0 (3:22:1) | - | - | - | - | - | - | - | - | - |
| HP ProBook 440 G9 | 8086:51c8 subsystem 103c:8977 | reference-tested | 2.2.0 (3:22:1) | 26.7.3 | yes | yes | yes | yes | yes | yes | no | experimental |
| - | 8086:7e28 | unsupported | - | - | - | - | - | - | - | - | - | - |
| - | 8086:7f50 | unsupported | - | - | - | - | - | - | - | - | - | - |
| - | 8086:a828 | unsupported | - | - | - | - | - | - | - | - | - | - |

- **reference-tested:** o makinede, `yes` ile işaretli özelliklerle test edildi.
- **candidate:** test edilmiş bir makineyle aynı platform ve veri, ama sizin makinenizde test edilmedi. Yalnızca `-voodoosofcandidate` boot-arg'ı ile kullanılır. Diğer Alder Lake-P laptoplar (başka subsystem kimliğiyle `51C8`) bu grupta. Bu sürümden önce SOF bu boot-arg olmadan da açılıyordu. Sizde çalışırsa laptopunuzun kendi profilini alabilmesi için lütfen bir "Support for another laptop" issue'su açın.
- **unsupported:** bilerek reddedilir. Nedenini açılış log'u yazar.

Laptop nasıl eklenir: [ADDING-HARDWARE.tr.md](ADDING-HARDWARE.tr.md). Eşleştirme nasıl çalışır: [ARCHITECTURE.tr.md](ARCHITECTURE.tr.md).

## Hangi Intel nesilleri

| Nesil | DSP / IPC | Durum |
|---|---|---|
| Alder Lake (12. nesil), örn. PCI `51C8` | cAVS 2.5, IPC3 | test makinesinde **çalışıyor** |
| Tiger Lake, Raptor Lake | cAVS 2.5, IPC3 | yakın ama test edilmedi: farklı firmware dosyası ve PCI kimlikleri |
| Meteor Lake, Arrow Lake, Lunar Lake (örn. `7F50`) | ACE, yalnızca IPC4 | **desteklenmiyor** |

Meteor Lake ve sonrası farklı bir DSP nesli (ACE) ve yalnızca yeni IPC4 protokolünü kullanır. Bu fork'taki açılış sırası, güç yönetimi ve IPC3 tekrarı onlara taşınamaz; destek, yeni bir sürücü yazmak demektir ve test edilecek böyle bir makine yok. Böyle bir makineniz varsa ve yine de yardım etmek isterseniz, gereken Linux verileri [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2) içinde listeleniyor.

## Başka bir laptop için yardım

Yeni bir laptop, yeni sürücü kodu değil, `sof/profiles.json` içinde bir profildir. Yolun tamamı **[ADDING-HARDWARE.tr.md](ADDING-HARDWARE.tr.md)** içinde. Kısaca:

- **Alder Lake-P (`51C8`), test edilen HP değilse:** `-voodoosofcandidate` ile `candidate` profili deneyin, `SofMatch` değerini kontrol edin, sonra laptopunuz kendi profilini alabilsin diye verinizi gönderin.
- **Diğer cAVS (Tiger/Alder/Raptor Lake):** Linux'ta, dahili mikrofon çalışırken veriyi `sof/linux-capture/sof-trace.sh` ve `nhlt_parse.py` ile toplayın, sonra bir "Support for another laptop" issue'su açın. Laptopunuz bir `candidate` profil alır, siz de onu `-voodoosofcandidate` ile test edersiniz. Temiz bir testten sonra profil `reference-tested` olur.
- **ACE (Meteor Lake ve sonrası):** desteklenmiyor. `snd_sof.sof_debug=0xA00` ile alınmış kernel log'u, ses denetleyicisinin `lspci -nnvv` çıktısı ve NHLT tablosu yine de [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2) içinde memnuniyetle karşılanır.

Verilerde kernel log'unuz, ACPI tablolarınız ve kısa bir mikrofon kaydı bulunur. Paylaşmadan önce gözden geçirin.

## Katkıda bulunmak

Issue'lar ve pull request'ler memnuniyetle karşılanır. Issue açarken uygun şablonu seçin:

- **Bug report / Hata bildirimi** (`bug`): mikrofon çalışmıyor veya sorun çıkarıyor. Önce kext'in `/Library/Extensions` içinde ve `-voodoosof` değerinin ayarlı olduğunu kontrol edin, `kextstat | grep VoodooHDA` çıktısını ve [Çalıştığını kontrol etmek](#çalıştığını-kontrol-etmek) bölümündeki log komutunun çıktısını yapıştırın.
- **Support for another laptop / Başka bir laptop için destek** (`new hardware`): Linux'ta veri toplayabiliyorsunuz; bkz. [Başka bir laptop için yardım](#başka-bir-laptop-için-yardım).
- **Feature request / Özellik isteği** (`enhancement`, başlık `[Feature]: …`): yeni bir özellik veya iyileştirme.
- Soru için boş bir issue.

Tam kontrol listesi, yapıştırılacak komutlar ve değişikliklerin nasıl derlenip test edileceği [CONTRIBUTING.tr.md](CONTRIBUTING.tr.md) dosyasında.

## Derleme

```sh
./build-kext.sh                 # -> build/VoodooHDA.kext (cihaz adları İngilizce)
SOF_LANG=tr ./build-kext.sh     # Türkçe cihaz adları ("Dahili Mikrofon")
tools/SofMicBar/build.sh        # -> tools/SofMicBar/build/SofMicBar.app
```

Firmware, IPC tekrar verisi ve profil kataloğu `sof/` klasöründedir. Derleme bunları `sof/SHA256SUMS` ve `sof/profile_tool.py` ile doğrular (bkz. [sof/README.tr.md](sof/README.tr.md)).

## Kurulum

**Başlamadan önce** mevcut `VoodooHDA.kext` ve EFI'nizin bir kopyasını saklayın.

> **Kext'i OpenCore ile değil, `/Library/Extensions` içine kurun.** VoodooHDA, IOAudioFamily'ye bağlıdır. IOAudioFamily macOS 11 ve sonrasında sistem kernel koleksiyonundadır. OpenCore ise kext'leri açılış (boot) kernel koleksiyonuna enjekte eder ve IOAudioFamily orada yoktur. Bu yüzden enjeksiyon `OC: Prelinked injection VoodooHDA.kext (VoodooHDA.kext) - Invalid Parameter` hatasıyla başarısız olur ve kext hiç yüklenmez. Bu, normal VoodooHDA için de geçerlidir. `VoodooHDA.kext` dosyası `EFI/OC/Kexts` içinde veya `config.plist` dosyanızın `Kernel → Add` bölümünde varsa iki yerden de silin.

1. SIP, Apple imzası olmayan kext'lere izin vermelidir: `csr-active-config` değerinde en az bit 0 (`CSR_ALLOW_UNTRUSTED_KEXTS`, 0x1) açık olmalı. Test makinesi `03080000` kullanıyor.
2. Kext'i kurun: sürüm zipiyle, zipi açıp o klasörde `sudo bash install-kext.sh` çalıştırın (script kext'in yanındadır). Derlemeden kurarken `sudo bash install/install-kext.sh` (`build/VoodooHDA.kext` dosyasını kullanır) veya herhangi bir kext yolu verin. Script eski kext'i `~/VoodooHDA-backup/` klasörüne yedekleyip kopyayı doğrular, kext'leri iki isim değişikliğiyle yer değiştirir ve yardımcı kext koleksiyonunu yeniden oluşturur. Bu başarısız olursa ya da işlemi yarıda keserseniz eski kext'i geri koyup doğrular. Ortasında çökme veya elektrik kesintisi olursa bunu `sudo bash install-kext.sh --recover` yapar. macOS onay isterse (çıkış kodu 2) Sistem Ayarları → Gizlilik ve Güvenlik'ten izin verip `sudo bash install-kext.sh --finish` çalıştırın; o zamana kadar önceki kext saklanır ve `--recover` ona geri döner. `--dry-run` hiçbir şeyi değiştirmeden her şeyi kontrol eder; `--help` çıkış kodlarını listeler. macOS sistem yazılımının engellendiğini söylerse Sistem Ayarları → Gizlilik ve Güvenlik'ten izin verin.
3. `boot-args` değerine **`-voodoosof`** ekleyin (`NVRAM → Add → 7C436110-AB2A-4BBB-A880-FE41995C9F82 → boot-args`) ve yeniden başlatın.
4. İsteğe bağlı: menü çubuğu uygulaması için `SofMicBar.zip` dosyasını açıp o klasörde `sudo bash install-sofmicbar.sh` çalıştırın (ya da `tools/SofMicBar/build.sh` sonrasında `sudo bash install/install-sofmicbar.sh`), sonra uygulamanın menüsünden "Açılışta başlat"ı açın. Uygulama sistem dilini izler (Türkçe veya İngilizce). Dili zorlamak için `defaults write local.voodoohda.sofmicbar language tr` (veya `en`) çalıştırıp uygulamayı yeniden başlatın.

Geri almak için `-voodoosof` parametresini silin. VoodooHDA o zaman yeniden normal haliyle çalışır.

### Açılış parametreleri

| boot-arg | Etkisi |
|---|---|
| `-voodoosof` | SOF/DMIC desteğini açar (zorunlu) |
| `-voodoosofcandidate` | `candidate` profili de kullanır (o makinede henüz test edilmemiş) |
| `voodoosofnr=0\|1\|2` | gürültü azaltmalı ikinci cihaz: kapalı / açık, %50 (varsayılan) / açık, %100 |
| `voodoosofpm=0` | DSP'yi boştayken tamamen açık tutar (D0i3 yok) |
| `-voodoosofdbg` | ayrıntılı log (register dökümleri, her IPC) |
| `voodoosofstep=1..4` | yalnızca hata ayıklama için: probe / ROM init / firmware açılışı / IPC adımından sonra durur |

### Çalıştığını kontrol etmek

```sh
kextstat | grep VoodooHDA
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact
```

Normal bir açılış yaklaşık on satır log yazar: `enabled`, `FW_READY: version 2.2.0 …`, `firmware boot complete`, `ready`, `capture engine published` ve birkaç saniye sonra `DSP idle: D0i3`.

`tools/sof-test/` klasöründe (`tools/sof-test/build.sh` ile derlenir) küçük komut satırı araçları var:

- `rec` bir cihazdan kayıt alıp seviyesini yazar.
- `sofctl` sessize almayı ve gürültü azaltma gücünü okur veya ayarlar. `sofctl status` sürücünün sağlık sayaçlarını yazar (durum, IPC zaman aşımları, D0i3 giriş ve çıkışları, kurtarmalar, bekçi yeniden başlatmaları, son hata); `ioreg -l -w0 | grep SofHealth` aynısını gösterir.
- `stress.sh` iki mikrofonu defalarca, aynı anda ve iç içe açıp kapatır, kayıt sırasında sessize almayı ve gürültü azaltma gücünü değiştirir, DSP'nin uyuyup uyanmasını sağlar. Sonra kernel log'unda hata arar. Birkaç dakika sürer ve diske hiçbir şey kaydetmez.

Kayıt sırasında konum donarsa ya da DSP yanıt vermeyi keserse sürücü mikrofon akışını kendiliğinden yeniden başlatır (önce yalnızca akışı, gerekirse bütün DSP'yi; açılış başına en fazla 5 kez, 10 sn arayla). `sofctl test stall` ve `sofctl test ipc` iki durumu da taklit eder, ama yalnızca `-voodoosofdbg` ile açıldıysa.

## Nasıl çalışıyor (kısaca)

1. VoodooHDA başlarken `VoodooHDASof` DSP BAR'ını eşler. Sonra Linux'un `hda_dsp_cl_boot_firmware_iccmax()` sırasını izler: core 0'ı açar, ROM init'i çalıştırır, imzalı firmware'i HDA kod yükleyici DMA'sı üzerinden gönderir ve `FW_READY` (IPC3) mesajını bekler.
2. Linux'un `sof-hda-generic-2ch.tplg` için gönderdiği IPC3 mesajlarını tekrar oynatır: pipeline, ses seviyesi bileşeni ve DMIC DAI ayarı.
3. `VoodooHDASofEngine` (bir `IOAudioEngine`) örnekleri doğrudan DMIC host DMA halkasından alır. Konumlar yoklanarak (polling) okunur, kesme kullanılmaz. Böylece VoodooHDA'nın kesme yoluna dokunulmaz. Gürültü azaltmalı motor RNNoise'u `convertInputSamples` içinde çalıştırır.
4. Boştayken D0I3C register'ına yazar ve compact `PM_GATE` IPC'si gönderir. Bu, `hda_dsp_set_D0_state()` ile aynı sıradır.
5. Sürücünün kendi iş kuyruğunda, hiçbir zaman ses iş kuyruğunda olmayan bir bekçi çalışır. Bir motor kayıt konumunun donduğunu görürse ya da biri kayıt yaparken bir IPC zaman aşımına uğrarsa, bekçi DMIC akışını yeniden başlatır (`TRIG_STOP`/`PCM_FREE`, sonra yeniden `PCM_PARAMS`/`TRIG_START`). IPC bozulduysa önce DSP'yi kapatıp yeniden açar. Her yeniden başlatma yeni bir "kayıt nesli" başlatır: motorlar zaman damgalarını buna göre yeniden ayarlar ve gürültü azaltma sıfırdan başlar.

Register düzeni ve sıralar Linux SOF sürücüsünden (`sound/soc/sof/intel/`) uyarlandı. Kaynak koddaki yorumlar her parçanın hangi Linux fonksiyonundan geldiğini belirtir.

## Lisanslar ve emeği geçenler

- **VoodooHDA**: BSD 2-Clause, bkz. [LICENSE](LICENSE) ve [README-VoodooHDA.md](README-VoodooHDA.md). © CloverHackyColor, Slice ve VoodooHDA yazarları.
- **SOF desteği** (`tranc/VoodooHDASof*`): BSD 3-Clause. Linux SOF Intel sürücüsünden uyarlandı. O sürücünün SOF kısımları GPL-2.0-only VEYA BSD-3-Clause olarak çift lisanslıdır, © Intel Corporation. Burada BSD-3-Clause seçeneği kullanıldı.
- **SOF firmware** (`sof/firmware/sof-adl.ri`): [thesofproject/sof-bin](https://github.com/thesofproject/sof-bin) deposundan değiştirilmemiş ikili dosya, © Intel Corporation ve diğerleri. Bkz. [sof/firmware/LICENCE.Intel](sof/firmware/LICENCE.Intel).
- **RNNoise** v0.1.1 (`tranc/rnnoise/`): BSD 3-Clause, © Xiph.Org Foundation, Mozilla, Jean-Marc Valin. Bkz. [tranc/rnnoise/COPYING](tranc/rnnoise/COPYING). Çekirdekte çalışacak şekilde uyarlandı, bkz. [README.voodoo](tranc/rnnoise/README.voodoo).

Yukarıdaki lisanslarda belirtildiği gibi HİÇBİR GARANTİ yoktur. Intel, HP ve Apple sahiplerinin ticari markalarıdır. Bu proje hiçbiriyle bağlantılı değildir.
