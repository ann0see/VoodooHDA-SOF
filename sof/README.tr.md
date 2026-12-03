# Kext'e gömülen SOF verileri

[English](README.md) | **Türkçe**

`build-kext.sh`, `VoodooHDA.kext` içindeki SOF bölümünü **profil kataloğu** `profiles.json` dosyasından derler. `SHA256SUMS` içindeki her dosya önce özel bir kopyaya alınıp doğrulanır. Ardından `profile_tool.py` kataloğu kontrol edip sürücünün salt okunur tablolarını yazar. Her firmware dosyası, kaç profil kullanırsa kullansın, bir kez gömülür.

| Katalog bölümü | Ne söyler |
|---|---|
| `firmware` | her imzalı dosya için bir kayıt: dosya, IPC protokolü, doğrulandığı platformlar |
| `topologies` | bir IPC3 mesaj listesi (`ipc-replay.json`), isimli işlemlere bölünmüş: `init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`; ayrıca `switch`/`volume` kontrolleri |
| `profiles` | doğrulanmış bir cihaz: PCI eşleşmesi, platform, firmware, topoloji, kayıt biçimi, durum (`reference-tested` ya da `candidate`) |

`profile_tool.py check` şunları reddeder: bilinmeyen anahtarlar, eksik referanslar, IPC4, bilinmeyen platform, 48 kHz/2 kanal/16 bit dışındaki kayıt biçimleri, yanlış IPC3 komut kelimeleri veya boyutları, sırası bozuk ya da arada boşluk bırakan işlemler, init'in oluşturduğunu serbest bırakmayan teardown, aynı firmware ya da topoloji içeriğinin iki kez yer alması ve iki farklı profile götüren PCI kimliği. Sürücü açılışta tek bir profil seçer, uygun profil yoksa SOF kapalı kalır. Seçtiği profili sonradan değiştirmez. `tests/test-profile-tool.sh` bu kuralları sınar ve referans profili `tests/golden/hp-probook-440-g9.txt` dosyasına sabitler.

| Dosya | Nedir | Kaynak / lisans |
|---|---|---|
| `firmware/sof-adl.ri` | Alder Lake için Intel imzalı Sound Open Firmware (SOF 2.2.0, IPC3, ABI 3:22:1) | [thesofproject/sof-bin](https://github.com/thesofproject/sof-bin) `v2.2.x/sof-v2.2/intel-signed/sof-adl.ri`, değiştirilmeden (git blob `7f5246dd…`). Lisans: `firmware/LICENCE.Intel` (BSD-3-Clause ve diğerleri; yeniden dağıtıma izin verir) |
| `profiles.json` | Profil kataloğu (yukarıya bakın) | bu depo |
| `ipc-replay.json` | Firmware açıldıktan sonra Linux'un gönderdiği IPC3 mesajları, içerikleriyle birlikte: topoloji `sof-hda-generic-2ch.tplg` (sof-bin `sof-tplg-v2.2.1`), DMIC DAI ayarı, PCM parametreleri vb. | Linux 6.x çalışan bir HP ProBook 440 G9'da `linux-capture/sof-trace.sh` ile kaydedildi, sonra `linux-capture/sof_ipc_extract.py` ile dönüştürüldü |

Kext firmware'i başlatır, sonra #0–19 numaralı mesajları tekrar oynatır (pipeline, bileşenler, DMIC DAI ayarı). Her kayıt başlangıcında ve bitişinde #20–23'ü (PCM parametreleri, tetikleme başlat/durdur, PCM serbest bırakma) DMA adreslerini içine yazarak gönderir. #24–31 kext kaldırılırken topolojiyi serbest bırakır.

## Başka bir laptop

Tekrar oynatılan veriler, Linux'un **bu** makine için çıkardığı DMIC ayarlarını içerir (PDM saatleri, mikrofon sayısı, …). Aynı yapıdaki laptoplarda çalışır: Alder Lake, HDA kodek artı DSP üzerinde 2 kanallı DMIC ve Linux'ta `sof-hda-generic-2ch.tplg`. Bunlardan farklı her makine için:

1. Laptopta Linux açın ve dahili mikrofonun orada SOF ile çalıştığından emin olun.
2. `sudo bash linux-capture/sof-trace.sh setup` çalıştırın, yeniden başlatın, sonra `sudo bash linux-capture/sof-trace.sh collect` çalıştırın. Denetleyiciniz veya DMIC aygıtınız farklıysa `--pci` (`lspci -D`) ve `--dmic` (`arecord -l`) verin; `--help` bütün seçenekleri listeler. Çıktı klasöründe bir `MANIFEST.txt` vardır; yalnızca `COMPLETE` (çıkış kodu 0) diyorsa kullanın. `PARTIAL` (çıkış kodu 2) neyin eksik olduğunu listeler. `collect` değiştirdiği hata ayıklama ayarlarını geri koyar ve kernel log'unu silmez; `cleanup` modprobe seçeneğini yeniden kaldırır. Klasörde kernel log'unuz, ACPI tabloları ve kısa bir mikrofon kaydı bulunur; paylaşmadan önce gözden geçirin.
3. `python3 -I linux-capture/sof_ipc_extract.py ~/sof-ref/trace-*/dmesg-trace.txt ipc-replay.json` çalıştırın.
4. Var olan topolojilerle karşılaştırın. Mesajlar aynıysa yeni cihaza yalnızca var olan topolojiyi ve firmware'i gösteren bir profil yeter. Farklıysa kendi dosyası ve işlemleriyle (`ops`, `controls`) yeni bir topoloji kaydı ekleyin. Yapı aynı kaldığı sürece sürücü kodunda değişiklik gerekmez.
5. Profili `"status": "candidate"` ile ekleyin. `SHA256SUMS` dosyasını güncelleyin (`shasum -a 256 firmware/sof-adl.ri firmware/LICENCE.Intel ipc-replay.json profiles.json > SHA256SUMS`, yeni dosyalar da eklenerek), ardından `python3 -I profile_tool.py check profiles.json ../tranc/VoodooHDASof.h` çalıştırın. Profil ancak gerçek makinede test edildikten sonra `reference-tested` olur.

Diğer platformlar (Tiger Lake `sof-tgl.ri`, Raptor Lake) kendi firmware kaydına ve sürücünün uyguladığı bir platforma ihtiyaç duyar. `profile_tool.py` bilmediği platformları reddeder. Bunlar test edilmedi. Meteor Lake ve sonrası (ACE, IPC4) ayrı bir backend ister ve reddedilir.

`linux-capture/nhlt_parse.py`, BIOS'un bildirdiği DMIC uç noktalarını gösteren ACPI NHLT tablosunu çözer.
