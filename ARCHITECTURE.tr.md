# Mimari: tek sürücü, birçok laptop

[English](ARCHITECTURE.md) | **Türkçe**

Bu VoodooHDA fork'unun SOF bölümü üzerinde yazıldığı tek laptopun ötesine, her laptop için ayrı bir sürücü gerekmeden nasıl genişleyecek? Bu belge onu anlatıyor. Hedef şu: **her platform için bir backend, her firmware için tek kopya, her topoloji için ortak bir şablon ve bir cihazın gerçekten ihtiyaç duyduğu kadar istisna.** Bu tasarımın gerçek sınavı, doğrulanmış ikinci cihaz olacak. O zamana kadar `reference-tested` olan tek cihaz HP ProBook 440 G9.

Yeni bir laptop için pratik adımlar [ADDING-HARDWARE.tr.md](ADDING-HARDWARE.tr.md) içinde.

## Katmanlar

```text
PCI kimliği + subsystem + revizyon       (NHLT imzası: kullanıcı alanında kontrol edilir)
                 |
                 v
        profil eşleştirme (kernel, salt okunur tablolar)
                 |
    +------------+-------------+
    |            |             |
 platform     firmware      topoloji + kayıt biçimi
 (backend)    (tek dosya)   (isimli işlemler, kontroller)
    |            |             |
    +------------+-------------+
                 |
                 v
   ortak SOF çekirdeği: DMA, IPC, boot, kayıt, kurtarma, bekçi, D0i3, SofHealth
                 |
                 v
   CoreAudio motorları, RNNoise, yakın ses kapısı
```

## Veri: `sof/profiles.json` (şema 2)

| Bölüm | Ne söyler | `sof/profile_tool.py` neyi kontrol eder |
|---|---|---|
| `platforms` | backend (`ipc3-cavs`), aday PCI kimlikleri, kayıt modları, izinli quirk'ler | backend uygulanmış mı, PCI kimlikleri tekil mi, kayıt modları sürücünün derlendiği biçim mi, quirk'ler biliniyor mu |
| `firmware` | dosya, IPC, sürüm, ABI, platformlar | `SHA256SUMS` ile SHA-256; sürüm ve ABI dosyanın genişletilmiş manifestinden okunur; aynı dosya iki kez olmaz |
| `topologies` | IPC3 mesaj listesi; `init` / `pcm_params` / `trigger_start` / `trigger_stop` / `pcm_free` / `teardown` işlemleri; `switch` / `volume` kontrolleri | komut kelimeleri, boyutlar, işlem sırası ve yapısı, kaynak kimlikleri (her connect, kontrol, trigger ve free init'in oluşturduğu bir şeyi göstermeli; teardown hepsini bir kez serbest bırakmalı), aynı topoloji iki kez olmaz |
| `profiles` | eşleşme kuralları (PCI + isteğe bağlı subsystem / revizyon), platform, firmware, topoloji, kayıt biçimi, NHLT imzası, quirk'ler, durum, test edilen özellikler | referanslar, kayıt biçiminin bir platform modu olması, kural çakışmaları, `reference-tested` için test kaydı zorunlu |
| `unsupported` | bilerek reddedilen PCI kimlikleri ve nedeni | hiçbir platform bunları sahiplenmez |

Derleme, `SHA256SUMS` içindeki her dosyanın bir kopyasını alır, kontrolleri çalıştırır, her firmware dosyasını bir kez gömer ve salt okunur C++ tabloları üretir (`sof_profiles.cpp`). Kernel hiçbir zaman JSON ayrıştırmaz ve dosya yüklemez. Katalog hash'i, profiller, firmware dosyaları, topolojiler ve kayıt modları `build/VoodooHDA.kext.build-info` dosyasına ve kext'in `VoodooSofCatalog` Info.plist anahtarına yazılır. `SOF_PROFILES=a,b ./build-kext.sh` yalnızca o profilleri içeren bir kext derler.

## Eşleştirme (kernel)

1. PCI kimliği `unsupported` listesindeyse SOF kapalı kalır; neden log'a yazılır ve yayınlanır.
2. Değilse en özgül eşleşen kural kazanır: subsystem ve revizyonun her biri özgüllüğü artırır. Eşit özgüllükte iki kural farklı profil seçerse durum **belirsiz** olur ve SOF kapalı kalır.
3. Hiçbir kural yoksa ama PCI kimliği bir platformunsa durum **doğrulanmış profil yok** olur ve SOF kapalı kalır.
4. Profilin backend'i, kayıt biçimi ve firmware boyutu, kext'in derlendiği değerlerle aynı olmalıdır.
5. `candidate` profil yalnızca `-voodoosofcandidate` boot-arg'ı ile kullanılır.

Sonuç, SOF kapalı kalsa da VoodooHDA cihazında `SofMatch` olarak yayınlanır (`MatchState`, `Reason`, `Profile`, `SchemaVersion`). Profil bir kez seçilince o açılış boyunca değişmez; kurtarma ve bekçi de aynı profili kullanır. HDA codec yolu her durumda çalışmaya devam eder.

| Durum | Karar |
|---|---|
| Yeni marka, aynı PCI kimliği, aynı DMIC/ABI/topoloji | var olan veriyi gösteren bir profil (ya da kural) eklenir; test edilir, sonra `reference-tested` olur |
| Aynı PCI kimliği, farklı DMIC ayarı | kendi topolojisi (ve NHLT imzası), kendi subsystem kuralı |
| Aynı PCI kimliği, NHLT yok ya da okunamıyor | yalnızca açıkça doğrulanmış bir model profili |
| Farklı PCI kimliği, aynı backend | platform kontrol edildikten sonra kendi platform kaydı |
| Aynı model, yeni BIOS / NHLT | imza karşılaştırılır (`nhlt_parse.py --diff`), değiştiyse yeniden test edilir |
| ACE / IPC4 | ayrı bir backend olana kadar `unsupported` |
| Birden çok profile uyuyor | belirsiz, hiçbir şey denenmez |

## Durumlar

| Plandaki durum | Sürücüde |
|---|---|
| UNMATCHED / MATCHED / VALIDATED | `SofMatch.MatchState` |
| INITIALIZING / READY | firmware boot + topoloji `init` (`SofHealth.State` = `idle`, `idle-d0i3`) |
| CAPTURING / IDLE | `capturing` / `idle`, `idle-d0i3` |
| RECOVERING | bekçi / `recoverDsp` (`WatchdogRestarts`, `Recoveries`, `RecoveryAttempts` sayaçları) |
| FAILED / SOF_DISABLED | `dsp-down`, `ipc-broken`, `LastError`; kurtarma hakkı bitince SOF bir sonraki açılışa kadar kapalı kalır |

Değişmezler:
- Bir profil eşleşmeden DSP'ye hiçbir şey yazılmaz.
- Her DSP örneği tek bir platforma ve tek bir firmware'e bağlıdır.
- Kurtarma profili, firmware'i ya da topolojiyi asla değiştirmez.
- Yarım kalan bir topoloji init'i, tam olarak ilerlediği yere kadar serbest bırakılır. Her free, kaynağını oluşturan init mesajını bilir.
- IPC bozukken kontrol mesajı gönderilmez.
- Desteklenmeyen bir profile yedek olarak referans ayarı uygulanmaz.

Yaşam döngüsü adımlarının sırası ve geri alma yolları `tranc/VoodooHDASofLogic.h` dosyasında (IOKit'siz) durur. Bu kodu hem sürücü hem de mock testler kullanır.

## Testler

| Nerede | Ne | Plan |
|---|---|---|
| `tests/test-profile-tool.sh` | golden referans profil (eski sabit numaralarla bağımsız karşılaştırma), her katalog kuralı, belirlenimcilik, seçim, manifest, compare, matris | 20.1 V01–V20 |
| `tests/test-sof-logic.sh` | sürücünün yaşam döngüsü kodu, hata veren bir mock'a karşı: yarım init/teardown, başlatma/durdurma ve geri alma, bekçinin bekleme süresi ve hakkı, kural eşleştirme | 20.2 L01–L04, L07, L08 |
| `tests/test-nhlt.sh` | NHLT sınırları, ilgisiz değişikliklerde sabit kalan imza, ilgili değişikliklerin raporlanması | V14, V16, V17 |
| `tests/test-replay-tool.sh` | referans kaydın özgün sözleşmesi | V01 |
| gerçek donanım, `tools/sof-test/stress.sh` | boot, kayıt, iki cihaz, sessize alma/ses seviyesi, uzun kayıt, D0i3, bekçi. L05 (iki motor), L06 (kurtarma sırasında durdurma) ve L09 (sağlık) IOKit'e bağlı olduğu için burada kontrol edilir | 20.3 |

Mock ve CI sonuçları hiçbir zaman donanım sonucu olarak sunulmaz.

## Kararlar (ADR)

| | Karar | Alternatif neden seçilmedi |
|---|---|---|
| ADR-01 | birden çok profili destekleyen statik IPC3 tabloları | tam dinamik bir SOF topoloji yorumlayıcısı çalışan sürücüyü riske atar |
| ADR-02 | firmware içeriğe göre tekilleştirilir | her laptop için ayrı dosya, ~513 KiB'ı boşuna tekrar eder |
| ADR-03 | platform backend'i ve firmware ayrı kavramlar | aynı IPC protokolü aynı register'lar, boot ve güç yönetimi demek değildir |
| ADR-04 | eşleştirme doğrulanmış donanım verisiyle yapılır | marka adı ya da tek bir PCI kimliği yanlış olabilir |
| ADR-05 | katalog derlemede kontrol edilir, kernel'de tipli tablolar | kernel'de bir JSON okuyucu hem saldırı yüzeyi hem bakım yüküdür |
| ADR-06 | veriler kullanıcı alanında normalleştirilip karşılaştırılır | bilinmeyen firmware ya da topolojiyi kernel'de deneyerek keşfetmek güvenilir değildir |
| ADR-07 | şimdilik tek kayıt biçimi | biçim değişikliği DMA, PCM, CoreAudio ve RNNoise'u birlikte etkiler |
| ADR-08 | ACE / IPC4 gelecekte ayrı bir backend olacak | IPC4, komut numaraları değişmiş bir IPC3 değildir |

## Bilerek yapılmayanlar

Yapılmayanlar:
- Her SOF makinesinin çalışacağı iddia edilmez.
- Bilinmeyen bir register düzenine ya da firmware'e otomatik geri dönülmez.
- İmzalı firmware asla değiştirilmez.
- Başkalarının gönderdiği veriler yalnızca incelemeden sonra ve `candidate` olarak girer.

İkinci bir cihaz ya da yeni donanım gerektirdiği için hâlâ açık olanlar:
- doğrulanmış ikinci profil (plan PR-08)
- Tiger/Raptor Lake gibi yeni IPC3 platformları (PR-11)
- başka kayıt biçimleri ve topolojiler (PR-12)
- ACE/IPC4 backend'i (PR-13)
