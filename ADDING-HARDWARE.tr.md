# Başka bir laptop eklemek

[English](ADDING-HARDWARE.md) | **Türkçe**

Yeni bir laptop, yeni sürücü kodu demek değildir. [`sof/profiles.json`](sof/profiles.json) içinde bir **profil** demektir. Profil iki şeyi söyler: bu hangi makine (PCI kimliği, subsystem, isteğe bağlı olarak revizyon) ve hangi firmware, topoloji ve kayıt biçimini kullanıyor. Profil önce `candidate` olarak girer. Ancak o laptopta test edildikten sonra `reference-tested` olur. Eşleştirmenin nasıl çalıştığı: [ARCHITECTURE.tr.md](ARCHITECTURE.tr.md).

A bölümü laptop sahipleri için, B bölümü profili yazan kişi için (çoğunlukla proje sahibi).

## A bölümü: laptop sizde

### 1. Nesli kontrol edin

Ses denetleyicinizin PCI kimliğini bulun:
- macOS'ta: `ioreg -rxc IOPCIDevice -d1 | grep -E '^\+-o|"class-code"|"device-id"' | grep -B1 -A1 '<00030400>'` (`<c8510000>`, `51C8` demektir)
- Linux'ta: `lspci -nn | grep -i audio`

| Nesil | Örnek PCI kimlikleri | Ne yapabilirsiniz |
|---|---|---|
| Alder Lake-P (12. nesil) | `51C8` | 2. adım: macOS'ta mevcut aday profili deneyin |
| diğer cAVS: Tiger Lake, Raptor Lake, diğer Alder Lake | `A0C8`, `51CA`, `7A50`, … | 3. adım: Linux verisi gönderin. Yeni bir platform kod gerektirebilir (B bölümü, durum 4) |
| ACE: Meteor, Arrow, Lunar Lake ve sonrası | `7E28`, `7F50`, `A828` | desteklenmiyor (yalnızca IPC4). Veri yine de [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2) içinde memnuniyetle karşılanır |

### 2. Alder Lake-P (`51C8`): aday profili deneyin

`51C8` olan ama subsystem kimliği test edilen HP'den farklı laptoplar, HP'nin verisini `adl-p-generic-2ch` adlı `candidate` profil olarak alır. Kext'i README'deki gibi kurun. boot-args'ta `-voodoosof` yanına **`-voodoosofcandidate`** ekleyin, yeniden başlatın ve şunları çalıştırın:

```sh
ioreg -l -w0 | grep -o '"SofMatch" = {[^}]*}'
ioreg -l -w0 | grep -o '"SofHealth" = {[^}]*}'
/usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact | grep -iE 'profile|error|FAILED|disabled'
```

`MatchState` değeri `matched`, `Profile` değeri `adl-p-generic-2ch` olmalı. QuickTime'da "Dahili Mikrofon" ile birkaç saniye kayıt yapın. Çalışsa da çalışmasa da 3. adımla devam edin: laptopunuz kendi profilini ancak sizin verinizle alabilir. Kext hatası makineyi kernel panic'e sokabilir, geri dönebileceğiniz çalışan bir kext saklayın.

### 3. Linux'ta veriyi toplayın

Güncel bir dağıtım kullanın ve dahili mikrofonun orada SOF ile çalıştığından emin olun (`arecord -l` bir DMIC cihazı listelemeli). Sonra:

```sh
sudo bash sof/linux-capture/sof-trace.sh setup      # SOF IPC log'unu açar
# yeniden başlatın
sudo bash sof/linux-capture/sof-trace.sh collect    # sizinkiler farklıysa --pci 0000:00:1f.3 --dmic hw:X,Y ekleyin
```

Çıktı klasörünü (`~/sof-ref/trace-*`) yalnızca `MANIFEST.txt` dosyası `COMPLETE` diyorsa kullanın. `sudo bash sof/linux-capture/sof-trace.sh cleanup` log'u yeniden kapatır. Live USB'de `setup` yerine kernel komut satırına `snd_sof.sof_debug=0xA00` ekleyin, çünkü live USB `/etc` içindekileri yeniden başlatınca unutur.

Ayrıca şunları çalıştırın:

```sh
lspci -nnv -s 00:1f.3 | head -3                    # PCI kimliği ve subsystem
cat /sys/bus/pci/devices/0000:00:1f.3/revision
sudo dmesg | grep -iE 'Firmware file|Firmware info|Firmware: ABI|Topology file'
python3 -I sof/linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml   # DMIC imzasıyla biter
```

### 4. Issue açın

**Support for another laptop / Başka bir laptop için destek** şablonunu kullanın. 3. adımdaki her şeyi yapıştırın ya da ekleyin; 2. adımı denediyseniz sonucunu da yazın. Klasörde kernel log'unuz, ACPI tablolarınız ve kısa bir mikrofon kaydı var, önce gözden geçirin. Seri numarası ve benzeri kişisel bilgileri paylaşmayın.

### 5. Aday derlemeyi test edin

Size kendi profilinizle (`candidate`) derlenmiş bir kext gelir. `-voodoosof -voodoosofcandidate` ile açın ve şunları gönderin:

- 2. adımdaki üç komutun çıktısı,
- sürümdeki `sof-test-tools.zip` içindeki `./stress.sh` sonucu (ya da repodan `tools/sof-test/build.sh` ile derleyin; zipten çıkardıktan sonra o klasörde bir kez `xattr -cr .` çalıştırın). Bu araç her kontrolü yapabildiğinde `OK: no problem found` der, yapamadığında demez.
- neyi test ettiğiniz: kayıt, gürültü azaltmalı cihaz, sessize alma ve giriş seviyesi, iki cihaz aynı anda, daha uzun bir kayıt, boşta bekleme (D0i3) ve uyku/uyanmanın çalışıp çalışmadığı (henüz desteklenmiyor).

Bunlarla profil `reference-tested` olabilir. Ondan sonra `-voodoosofcandidate` gerekmez.

## B bölümü: profili yazmak

`sof/` içinde çalışın. Oradaki her dosya `SHA256SUMS` içinde listelenmeli. Derleme yalnızca `profile_tool.py check` komutunun kabul ettiklerini kullanır.

### 1. Çıkarın ve karşılaştırın

```sh
python3 -I linux-capture/sof_ipc_extract.py ~/sof-ref/trace-*/dmesg-trace.txt replay-<id>.json
python3 -I linux-capture/nhlt_parse.py ~/sof-ref/trace-*/firmware/NHLT.aml --signature
python3 -I profile_tool.py compare profiles.json ../tranc/VoodooHDASof.h replay-<id>.json --nhlt-signature <imza>
```

`compare` hiçbir zaman "destekleniyor" demez. Şu üç sonuçtan birini verir:

- `MATCHES_TOPOLOGY <id>`: IPC mesajları var olan bir topolojiyle aynı,
- `same shape, N message(s) differ`: işlemler aynı, DMIC/PCM ayarı farklı,
- `message types differ`: başka bir pipeline.

### 2. Gerekeni ekleyin

| Durum | Ne eklenir | Sürücü kodu |
|---|---|---|
| 1. aynı topoloji (tercihen aynı NHLT imzası) | var olan `firmware` ve `topology` kayıtlarını gösteren, eşleşme kuralı `{ "pci": "8086:xxxx", "subsystem": "vvvv:dddd" }` olan bir profil | yok |
| 2. aynı yapı, farklı mesajlar | replay dosyası + `ops` (`init`, `pcm_params`, `trigger_start`, `trigger_stop`, `pcm_free`, `teardown`; her biri `[ilk, son]`) ve `controls` (`switch`, `volume`: init içindeki kayıt anahtarı/ses seviyesi SET_VALUE mesajları) içeren bir `topologies` kaydı, ardından profil | yok |
| 3. farklı mesaj türleri | `profile_tool.py check` işlemlerini kabul ederse bir topoloji kaydı; etmezse sürücüde çalışma gerekir | belki |
| 4. başka bir cAVS PCI kimliği ya da nesil | bir `platforms` kaydı (ya da kimliğin var olan bir kayda eklenmesi), **ancak** o parçanın register'ları, boot ve güç sırası Linux'la karşılaştırılıp kontrol edildikten sonra. Başka bir firmware dosyası kullanıyorsa bir `firmware` kaydı (`version` ve `abi` dosyayla aynı olmalı) | inceleme, belki kod |
| 5. başka bir kayıt biçimi (4 mikrofon, 24 bit, …) | henüz yok: DMA, CoreAudio ve RNNoise 48 kHz / 2 kanal / 16 bit için yazılmış | evet (plan PR-12) |
| 6. ACE / IPC4 | nedeniyle birlikte bir `unsupported` kaydı | yeni bir backend (PR-13) |

Her yeni profil şöyle başlar:

```json
{
  "id": "uretici-model",
  "label": "Üretici Model",
  "platform": "cavs-adl-ipc3",
  "firmware": "sof-adl-v2.2",
  "topology": "sof-hda-generic-2ch",
  "match": [{ "pci": "8086:51c8", "subsystem": "vvvv:dddd" }],
  "capture": { "rate_hz": 48000, "channels": 2, "bits": 16, "ring_bytes": 65536, "period_bytes": 4096 },
  "nhlt": { "normalizer": 1, "signature": "<nhlt_parse.py --signature çıktısı>" },
  "quirks": [],
  "status": "candidate"
}
```

En özgül kural kazanır, bu yüzden subsystem kuralı laptopu genel `51C8` aday profilinden alır. Eşit özgüllükte farklı profil seçen iki kural derlemede reddedilir. Biri gözden kaçarsa açılışta reddedilir.

### 3. Kontrol edin ve derleyin

```sh
shasum -a 256 firmware/sof-adl.ri firmware/LICENCE.Intel ipc-replay.json profiles.json [yeni dosyalar] > SHA256SUMS
python3 -I profile_tool.py check profiles.json ../tranc/VoodooHDASof.h
cd .. && for t in tests/test-*.sh; do bash "$t" | tail -1; done     # golden referans profil değişmemeli
SOF_PROFILES=<id> ./build-kext.sh          # test edecek kişi için yalnızca o profili içeren bir kext
```

`build/VoodooHDA.kext.build-info` dosyası ve kext'in `VoodooSofCatalog` Info.plist anahtarı içine neyin girdiğini gösterir.

### 4. Testten sonra

Laptop sahibinin sonuçları (A bölümü, 5. adım) temizse:
1. `"status": "reference-tested"` yapın ve `tested` kaydını ekleyin: `macos` ve her özellik için `yes`/`no`/`partial`/`experimental`/`untested`.
2. README tablosunu `python3 -I profile_tool.py matrix profiles.json ../tranc/VoodooHDASof.h` ile yeniden üretin.
3. CHANGELOG'a bir satır ekleyin.
4. Pull request'i şablonla açın. CI/mock sonuçlarını ve donanım sonuçlarını ayrı tutun.
