# Katkıda bulunmak

[English](CONTRIBUTING.md) | **Türkçe**

Yardım etmek istediğiniz için teşekkürler! Bu, tek bir laptopta (HP ProBook 440 G9) geliştirilen ve test edilen bir hobi projesi, bu yüzden cevaplar gecikebilir. Ama her issue okunur.

## Hangi issue şablonu?

| Ne istiyorsunuz? | Şablon | Etiket |
|---|---|---|
| mikrofonun çalışmadığını veya sorun çıkardığını bildirmek | **Bug report / Hata bildirimi** | `bug` |
| laptopunuzun desteklenmesini istiyor ve Linux'ta veri toplayabiliyorsunuz | **Support for another laptop / Başka bir laptop için destek** | `new hardware` |
| yeni bir özellik veya iyileştirme istemek | **Feature request / Özellik isteği**, başlık `[Feature]:` ile başlar | `enhancement` |
| bir şey sormak | boş bir issue | `question` |

Meteor Lake ve sonrası (örneğin PCI `7F50`) yalnızca IPC4 kullanan ACE DSP'ye sahiptir ve desteklenmez. Sormadan önce [Hangi Intel nesilleri](README.tr.md#hangi-intel-nesilleri) bölümüne ve [issue #2](https://github.com/new-green/VoodooHDA-SOF/issues/2)'ye bakın.

## Hata bildirimi açmadan önce

1. **Kurulumu kontrol edin.** Kext `/Library/Extensions` içinde olmalı. OpenCore, macOS 11 ve sonrasında VoodooHDA'yı enjekte edemez (`OC: Prelinked injection VoodooHDA.kext - Invalid Parameter`). `-voodoosof` boot-args'ta olmalı.
2. Şunları çalıştırıp çıktıyı issue'ya yapıştırın:

   ```sh
   kextstat | grep VoodooHDA
   nvram boot-args
   /usr/bin/log show --last boot --predicate 'eventMessage CONTAINS "VoodooHDA SOF"' --style compact
   ioreg -rxc IOPCIDevice -d1 | grep -E '^\+-o|"class-code"|"device-id"' | grep -B1 -A1 '<00030400>'
   ```

   `kextstat` hiçbir şey yazmıyorsa kext hiç yüklenmemiştir; 1. adıma dönün. Son komut ses denetleyicinizi gösterir (`<c8510000>`, `0x51C8` demektir). zsh'te `/usr/bin/log` yazın: düz `log` bir kabuk komutudur ve hiçbir şey yazmaz.
3. Log sorunu netleştirmiyorsa boot-args'a `-voodoosofdbg` ekleyip bir kez açın ve o log'u yapıştırın.
4. Dahili mikrofonun Linux'ta SOF ile çalışıp çalışmadığını yazın. Bu, donanım sorununu sürücü sorunundan ayırır.

Komutları bu sayfadan olduğu gibi kopyalayın. Bazı editörler ve mesajlaşma uygulamaları `'` ve `"` işaretlerini eğik tırnağa çevirir, o zaman komutlar çalışmaz.

## Başka bir laptoptan veri

**[ADDING-HARDWARE.tr.md](ADDING-HARDWARE.tr.md)** belgesini izleyin:
- A bölümü laptop sahipleri içindir: nesli kontrol etmek, `51C8`'de aday profili denemek, Linux verisini toplamak, issue açmak, aday derlemeyi test etmek.
- B bölümü profili yazmak içindir: `sof_ipc_extract.py`, `profile_tool.py compare`, profil kaydı, `profile_tool.py check`, `SOF_PROFILES=<id> ./build-kext.sh` ve testten sonra `reference-tested`.

Nesle göre:
- **cAVS** (Tiger/Alder/Raptor Lake): kaydı yalnızca `MANIFEST.txt` dosyası `COMPLETE` diyorsa kullanın.
- **ACE** (Meteor Lake ve sonrası): desteklenmiyor. Hâlâ işe yarayan veriler için issue #2'ye bakın.

Kayıtlarda kernel log'unuz, ACPI tablolarınız ve kısa bir mikrofon kaydı bulunur. Eklemeden önce gözden geçirin. Seri numarası ve diğer kişisel bilgileri çıkarın.

## Kod

Pull request'ler memnuniyetle karşılanır. Lütfen küçük ve tek konulu tutun.

- **Derleme:** `./build-kext.sh` (Türkçe cihaz adları için `SOF_LANG=tr` ekleyin). Xcode Command Line Tools yeterli. Menü çubuğu uygulamasını `tools/SofMicBar/build.sh` derler.
- **Testler:**

  ```sh
  /bin/bash tests/test-install-kext.sh build/VoodooHDA.kext
  /bin/bash tests/test-install-sofmicbar.sh tools/SofMicBar/build/SofMicBar.app
  tests/test-sof-trace.sh
  tests/test-replay-tool.sh
  tests/test-profile-tool.sh
  tests/test-sof-logic.sh
  tests/test-nhlt.sh
  ```

  Gerçek sisteme hiç dokunmazlar. CI da bunları her script için `bash -n` ve ShellCheck ile birlikte çalıştırır. Shell script'leri macOS'un `/bin/bash` 3.2 sürümüyle çalışmaya devam etmeli.
- **Kernel kodu** (`tranc/`): gerçek donanımda test edin, ardından `tools/sof-test/stress.sh` çalıştırın. Pull request'te hangi laptopu, macOS sürümünü ve boot-args değerini kullandığınızı yazın ve açılış log'unu yapıştırın. Kext hatası makineyi kernel panic'e sokabilir, geri dönebileceğiniz çalışan bir kext saklayın.
- **Belgeler:** README, CHANGELOG ve bu dosya İngilizce ve Türkçe olarak var. Birini yazamıyorsanız pull request'te belirtin, çevirisi yapılır.
- **SOF verileri:** `sof/` içindeki her şey `sof/SHA256SUMS` ile doğrulanır. Yeni bir cihaz, yeni sürücü kodu değil, `sof/profiles.json` içinde bir profildir; gerçek makinede test edilene kadar durumu `candidate` olarak kalır. `python3 -I sof/profile_tool.py check sof/profiles.json tranc/VoodooHDASof.h` profili kontrol eder; `build-kext.sh` bunu her derlemede çalıştırır. Golden referans profili dahil `tests/test-profile-tool.sh` geçmeye devam etmelidir.

## Lisans

Katkıda bulunarak, katkınızın değiştirdiğiniz dosyaların lisansıyla yayımlanmasını kabul etmiş olursunuz: VoodooHDA için BSD 2-Clause, SOF desteği ve RNNoise için BSD 3-Clause. Bkz. [Lisanslar ve emeği geçenler](README.tr.md#lisanslar-ve-emeği-geçenler).
