# Kext'e gömülen SOF verileri

[English](README.md) | **Türkçe**

`build-kext.sh`, `VoodooHDA.kext` içindeki SOF bölümünü **profil kataloğu** `profiles.json` dosyasından derler. `SHA256SUMS` içindeki her dosya önce özel bir kopyaya alınıp doğrulanır. Ardından `profile_tool.py` kataloğu kontrol edip sürücünün salt okunur tablolarını yazar. Her firmware dosyası, kaç profil kullanırsa kullansın, bir kez gömülür.

| Katalog bölümü | Ne söyler |
|---|---|
| `platforms` | sürücünün backend'i olan bir DSP ailesi (`ipc3-cavs`): aday PCI kimlikleri, kayıt modları, izinli quirk'ler |
| `firmware` | her imzalı dosya için bir kayıt: dosya, IPC protokolü, sürüm ve ABI (dosyayla karşılaştırılır), doğrulandığı platformlar |
| `topologies` | bir IPC3 mesaj listesi (`ipc-replay.json`), isimli işlemlere bölünmüş: `init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`; ayrıca `switch`/`volume` kontrolleri |
| `profiles` | bir cihaz: eşleşme kuralları (PCI kimliği, isteğe bağlı subsystem ve revizyon), platform, firmware, topoloji, kayıt biçimi, NHLT imzası, quirk'ler, durum (`reference-tested` ya da `candidate`) ve test edilen özellikler |
| `unsupported` | bilerek reddedilen PCI kimlikleri (Meteor Lake ve sonrası) ve sürücünün log'a yazdığı neden |

`profile_tool.py check` şunları reddeder: bilinmeyen anahtarlar, eksik referanslar, IPC4, sürücüde olmayan bir backend, sürücünün derlendiği dışındaki kayıt biçimleri, sürümü ya da ABI'si katalogdan farklı firmware, yanlış IPC3 komut kelimeleri veya boyutları, sırası bozuk ya da boşluk bırakan işlemler, hiçbir şeyin oluşturmadığı kaynak kimlikleri (connect, kontrol, trigger, free), init'in oluşturduğu her şeyi tam bir kez serbest bırakmayan teardown, aynı firmware ya da topoloji içeriğinin iki kez yer alması ve iki farklı profil seçen kurallar. Sürücü açılışta eşleşen en özgül profili seçer (eşleşen yoksa SOF kapalı kalır) ve sonradan değiştirmez. `tests/test-profile-tool.sh` bu kuralları sınar ve referans profili `tests/golden/hp-probook-440-g9.txt` dosyasına sabitler. Tasarım [../ARCHITECTURE.tr.md](../ARCHITECTURE.tr.md) içinde.

| Dosya | Nedir | Kaynak / lisans |
|---|---|---|
| `firmware/sof-adl.ri` | Alder Lake için Intel imzalı Sound Open Firmware (SOF 2.2.0, IPC3, ABI 3:22:1) | [thesofproject/sof-bin](https://github.com/thesofproject/sof-bin) `v2.2.x/sof-v2.2/intel-signed/sof-adl.ri`, değiştirilmeden (git blob `7f5246dd…`). Lisans: `firmware/LICENCE.Intel` (BSD-3-Clause ve diğerleri; yeniden dağıtıma izin verir) |
| `profiles.json` | Profil kataloğu (yukarıya bakın) | bu depo |
| `ipc-replay.json` | Firmware açıldıktan sonra Linux'un gönderdiği IPC3 mesajları, içerikleriyle birlikte: topoloji `sof-hda-generic-2ch.tplg` (sof-bin `sof-tplg-v2.2.1`), DMIC DAI ayarı, PCM parametreleri vb. | Linux 6.x çalışan bir HP ProBook 440 G9'da `linux-capture/sof-trace.sh` ile kaydedildi, sonra `linux-capture/sof_ipc_extract.py` ile dönüştürüldü |

Kext firmware'i başlatır, sonra #0–19 numaralı mesajları tekrar oynatır (pipeline, bileşenler, DMIC DAI ayarı). Her kayıt başlangıcında ve bitişinde #20–23'ü (PCM parametreleri, tetikleme başlat/durdur, PCM serbest bırakma) DMA adreslerini içine yazarak gönderir. #24–31 kext kaldırılırken topolojiyi serbest bırakır.

## Başka bir laptop

Laptop sahipleri ve profil yazanlar için adım adım yol: [../ADDING-HARDWARE.tr.md](../ADDING-HARDWARE.tr.md). Aşağıdakiler bu klasörle ilgili teknik ayrıntılar.

Tekrar oynatılan veriler, Linux'un **bu** makine için çıkardığı DMIC ayarlarını içerir (PDM saatleri, mikrofon sayısı, …). Aynı yapıdaki laptoplarda çalışır: Alder Lake, HDA kodek artı DSP üzerinde 2 kanallı DMIC ve Linux'ta `sof-hda-generic-2ch.tplg`. Bunlardan farklı her makine için:

1. Laptopta Linux açın ve dahili mikrofonun orada SOF ile çalıştığından emin olun.
2. `sudo bash linux-capture/sof-trace.sh setup` çalıştırın, yeniden başlatın, sonra `sudo bash linux-capture/sof-trace.sh collect` çalıştırın. Denetleyiciniz veya DMIC aygıtınız farklıysa `--pci` (`lspci -D`) ve `--dmic` (`arecord -l`) verin; `--help` bütün seçenekleri listeler. Çıktı klasöründe bir `MANIFEST.txt` vardır; yalnızca `COMPLETE` (çıkış kodu 0) diyorsa kullanın. `PARTIAL` (çıkış kodu 2) neyin eksik olduğunu listeler. `collect` değiştirdiği hata ayıklama ayarlarını geri koyar ve kernel log'unu silmez; `cleanup` modprobe seçeneğini yeniden kaldırır. Klasörde kernel log'unuz, ACPI tabloları ve kısa bir mikrofon kaydı bulunur; paylaşmadan önce gözden geçirin.
3. `python3 -I linux-capture/sof_ipc_extract.py ~/sof-ref/trace-*/dmesg-trace.txt ipc-replay.json` çalıştırın.
4. Katalogla karşılaştırın: `python3 -I profile_tool.py compare profiles.json ../tranc/VoodooHDASof.h ipc-replay-yeni.json --nhlt-signature $(python3 -I linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml --signature)`.
   - Sonuç `MATCHES_TOPOLOGY` ise yeni cihaza, var olan topolojiyi ve firmware'i gösteren bir profil (subsystem kuralıyla) yeter.
   - Yapı aynı ama mesajlar farklıysa kendi dosyası ve işlemleriyle (`ops`, `controls`) yeni bir topoloji kaydı ekleyin. Sürücü kodu değişmez.
   - Sonuç her zaman `CANDIDATE_NOT_VALIDATED` olur. Bunu yalnızca o makinede yapılan test değiştirir.
5. Profili `"status": "candidate"` ile ekleyin. `SHA256SUMS` dosyasını güncelleyin (`shasum -a 256 firmware/sof-adl.ri firmware/LICENCE.Intel ipc-replay.json profiles.json > SHA256SUMS`, yeni dosyalar da eklenerek), ardından `python3 -I profile_tool.py check profiles.json ../tranc/VoodooHDASof.h` çalıştırın. Profil ancak gerçek makinede test edildikten sonra `reference-tested` olur.

Diğer platformlar (Tiger Lake `sof-tgl.ri`, Raptor Lake) kendi firmware kaydına ve sürücünün uyguladığı bir platforma ihtiyaç duyar. `profile_tool.py` bilmediği platformları reddeder. Bunlar test edilmedi. Meteor Lake ve sonrası (ACE, IPC4) ayrı bir backend ister ve reddedilir.

`linux-capture/nhlt_parse.py`, BIOS'un bildirdiği DMIC uç noktalarını gösteren ACPI NHLT tablosunu çözer.
