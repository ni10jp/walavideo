# 音源分離のAppleネイティブ移植試作

## TIGER-DnRの比較記録

比較では、変換済みの `speech.aimodel`、`music.aimodel`、`effects.aimodel` をApplication Supportの `walavideo/audio-source-models/jusperlee/tiger-dnr` に置いた。

```sh
export WALAVIDEO_TIGER=/private/tmp/walavideo-tiger-setup
mkdir -p "$WALAVIDEO_TIGER/walavideo-weights"
python3.13 -m venv "$WALAVIDEO_TIGER/env"
"$WALAVIDEO_TIGER/env/bin/python" -m pip install -r tools/walavideo-audio-separation-prototype/walavideo-conversion-requirements.txt
git -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false clone https://github.com/JusperLee/TIGER "$WALAVIDEO_TIGER/walavideo-tiger-source"
git -C "$WALAVIDEO_TIGER/walavideo-tiger-source" -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false checkout 9f18d4a10a7137e1ce8052cfb62215179f1287b6
for asset in config.json model.safetensors; do
  curl -fL "https://huggingface.co/JusperLee/TIGER-DnR/resolve/b7a5956/$asset" -o "$WALAVIDEO_TIGER/walavideo-weights/$asset" || exit
done
"$WALAVIDEO_TIGER/env/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-tiger.py \
  "$WALAVIDEO_TIGER/walavideo-tiger-source" "$WALAVIDEO_TIGER/walavideo-weights" "$WALAVIDEO_TIGER/tiger-dnr"
```

`model.safetensors` のSHA-256は `dd1c696e72f6adea0085ef1af640882a8260519ad666422835e387a5b4abdd2a`。出典とライセンスは[参照集](../../docs/meta/references.md#tiger-dnrの実写音声の分離)を参照。

## アプリ用のAudioSep

分離には `text.aimodel`、`mask.aimodel`、`tokenizer.json` を使う。下記でAudioSepの公開重みからCore AI資産を作る。配置先はApplication Supportの `walavideo/audio-source-models/audio-agi/audiosep`。App Sandboxが有効なビルドではWalaviのコンテナ側のApplication Supportを使う。[ライセンス通知](../../Packages/WalavideoAudioSeparation/THIRD_PARTY_NOTICES.md)

```sh
export WALAVIDEO_AUDIOSEP=/private/tmp/walavideo-audiosep-setup
mkdir -p "$WALAVIDEO_AUDIOSEP"
python3.13 -m venv "$WALAVIDEO_AUDIOSEP/env"
"$WALAVIDEO_AUDIOSEP/env/bin/python" -m pip install -r tools/walavideo-audio-separation-prototype/walavideo-conversion-requirements.txt
git clone https://github.com/Audio-AGI/AudioSep "$WALAVIDEO_AUDIOSEP/walavideo-audiosep-source"
git -C "$WALAVIDEO_AUDIOSEP/walavideo-audiosep-source" checkout 944583f18b84589dc965de3ad77525c945334252
curl -fL https://huggingface.co/nielsr/audiosep-demo/resolve/9188caa202a0d31845367e4dad8bb5549eddb4ba/pytorch_model.bin -o "$WALAVIDEO_AUDIOSEP/walavideo-audiosep-weights.bin"
curl -fL https://huggingface.co/FacebookAI/roberta-base/resolve/e2da8e2f811d1448a5b465c236feacd80ffbac7b/tokenizer.json -o "$WALAVIDEO_AUDIOSEP/walavideo-roberta-tokenizer.json"
"$WALAVIDEO_AUDIOSEP/env/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-audiosep.py \
  "$WALAVIDEO_AUDIOSEP/walavideo-audiosep-source" "$WALAVIDEO_AUDIOSEP/walavideo-audiosep-weights.bin" \
  "$WALAVIDEO_AUDIOSEP/walavideo-roberta-tokenizer.json" "$WALAVIDEO_AUDIOSEP/audiosep"
```

当時の[AudioSepの重み](https://huggingface.co/nielsr/audiosep-demo/tree/9188caa202a0d31845367e4dad8bb5549eddb4ba)と[RoBERTa tokenizer](https://huggingface.co/FacebookAI/roberta-base/tree/e2da8e2f811d1448a5b465c236feacd80ffbac7b)を使用した。重みのSHA-256は `37f1691fb067e2575f1ad1cfbfe44b7b3da18e52f33fcb2b0937b72952f11ba1`、tokenizerは `847bbeab6174d66a88898f729d52fa8d355fafe1bea101cf960dd404581df70e`。

## SAM Audio Smallの比較記録

SAM Audio Smallの学習済み重みをCore AI／Core MLへ変換し、Swiftで比較したときの手順。

## 確認した範囲

- 学習済みDiT、T5、DAC-VAEのencoder／decoderをCore AIへ変換。48 kHz・モノラル・10秒の固定音声を入力し、文章の条件、16段のmidpoint反復、波形の出力までSwiftで実行した。
- 検証音声はAppleの音声合成と合成した和音。対象指定は `speech`。参照側とトークン、初期ノイズ、watermarkのビット列を揃えた。decoderのwatermark処理は取り除いていない。
- Core MLも同じ学習済み重み・入力・float32で変換し、GPU／全計算資源／Neural Engine優先設定を順次測定した。設定は実際の演算配置を保証するものではない。float32のML ProgramはNeural Engineへ配置されないため、その設定だけでNeural Engineの速さを測ったとは扱わない。
- float16は別の実験としてfloat32参照との差を測る。Core AIにはAppleの `coreai_opt.casting.cast_fp32_to_fp16` を使い、Core MLにはML Programのfloat16変換を使う。入力素材は同じだが、内部の精度変換規則は同一ではない。
- float32の照合基準は相対RMSE `1e-4` 未満。基準を満たさない経路も測定値を残し、終了コードを失敗にする。数値の一致と分離品質の聴取評価は別である。

実測値・環境・取得物のSHA-256は[検証データ](../../docs/engineering/walavideo-audio-source-separation-coreai-2026-11-11.json)、構成と未完了事項は[調査記録](../../docs/research/walavideo-audio-source-separation-2026-11-11.md)を参照。

**当時の接続状況**：Swiftでのtoken化、可変長音声の窓処理、チャンネルごとの分離、分類の提案と確認、複数対象の音量変更、共通PCM・編集API・コックピットモードへの接続を追加した。一般音・細かな楽器の分離品質、定位・窓境界・重なる分類の聴取、実画面の操作確認、モデル配布UIは未完了。過去の固定tokenによる比較値と、現在の任意文章を受ける実装を区別する。

## 再現の準備

macOS 27.2.1、Apple Silicon、arm64 Release、Python 3.13で確認。モデルの重みと変換資産はリポジトリへ同梱しない。SAMの重みは配布元でのアクセス承認が必要。

```sh
export WALAVIDEO_PROBE=/private/tmp/walavideo-audio-separation-probe
python3.13 -m venv "$WALAVIDEO_PROBE/env-coreai"
"$WALAVIDEO_PROBE/env-coreai/bin/python" -m pip install -r tools/walavideo-audio-separation-prototype/walavideo-conversion-requirements.txt
python3 tools/walavideo-audio-separation-prototype/walavideo-fetch-source.py "$WALAVIDEO_PROBE/walavideo-sam-audio-source"
python3 tools/walavideo-audio-separation-prototype/walavideo-fetch-source.py "$WALAVIDEO_PROBE/walavideo-dacvae-source" --codec
```

必要な重みは `huggingface_hub.snapshot_download` で公式リポジトリから取得する。認証情報は既存のHugging Face認証を使い、コードやログへ書かない。

| リポジトリ | revision | 保存先・必要なファイル |
| --- | --- | --- |
| `facebook/sam-audio-small` | `20b65f56888142eebe7c37448c6f6b3b32600e9b` | `weights/sam-audio-small`：`config.json`, `checkpoint.pt`, `LICENSE` |
| `google-t5/t5-base` | `a9723ea7f1b39c1eae772870f3b547bf6ef7e6c1` | `weights/t5-base`：`config.json`, `model.safetensors`, `tokenizer.json`, `spiece.model`, `README.md` |

取得ソースはSAM `bb4c6999d2677c7402360e426afc01ddfad6dce0`、DAC-VAE `414c20785fc3a28373073ea8ef7a1316eeeaca6e`。変換前に取得ファイルのSHA-256を照合する。映像・候補評価の未使用依存を読み込まず、必要な公式のクラスとforwardを使う。

## 変換と実行

各Pythonツールの `--help` に引数を記す。代表例：

```sh
"$WALAVIDEO_PROBE/env-coreai/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-step.py checkpoint --source "$WALAVIDEO_PROBE/walavideo-sam-audio-source" --checkpoint "$WALAVIDEO_PROBE/weights/sam-audio-small" --output "$WALAVIDEO_PROBE/walavideo-step-trained" --reference-device mps
"$WALAVIDEO_PROBE/env-coreai/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-components.py encoder --checkpoint "$WALAVIDEO_PROBE/weights/sam-audio-small" --codec-source "$WALAVIDEO_PROBE/walavideo-dacvae-source" --samples 480000 --output "$WALAVIDEO_PROBE/walavideo-encoder-10s"
"$WALAVIDEO_PROBE/env-coreai/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-components.py decoder --checkpoint "$WALAVIDEO_PROBE/weights/sam-audio-small" --codec-source "$WALAVIDEO_PROBE/walavideo-dacvae-source" --samples 480000 --output "$WALAVIDEO_PROBE/walavideo-decoder-10s"
"$WALAVIDEO_PROBE/env-coreai/bin/python" tools/walavideo-audio-separation-prototype/walavideo-convert-components.py text --checkpoint "$WALAVIDEO_PROBE/weights/t5-base" --output "$WALAVIDEO_PROBE/walavideo-t5-coreai"
swift build -c release --package-path tools/walavideo-audio-separation-prototype --scratch-path "$WALAVIDEO_PROBE/swift-build"
```

Core MLは `--backend coreml`、DiTのfloat16実験は追加で `--precision float16`。Core MLのDiTではrank 6のRoPEを同じ偶奇成分の回転に書き換え、codecではLSTMを演算へ展開する。Core AIのELUも等価な式に展開する。参照値は書き換え前の公式forward・float32から得る。Core ML Tools 9.0は使用したTorch 2.13に未検証の警告を出すため、変換の完走だけで一致したとは扱わない。

バイナリの場所はこのXcode環境では `swift-build/out/Products/Release/walavideo-audio-separation-check`。別環境では `swift build --show-bin-path` で確認する。実行方法：

```sh
"$WALAVIDEO_PROBE/swift-build/out/Products/Release/walavideo-audio-separation-check" component "$WALAVIDEO_PROBE/walavideo-t5-coreai" gpu
"$WALAVIDEO_PROBE/swift-build/out/Products/Release/walavideo-audio-separation-check" pipeline "$WALAVIDEO_PROBE" coreai
```

`component` は準備・初回・5回の継続実行と中央値・出力読み戻し・相対誤差・プロセスのピークRSSを記録する。Core MLには `gpu`, `all`, `neural`, `cpu`、Core AIには `gpu`, `neural` を指定できる。ピークRSSにはコンパイル中の一時メモリも含む。準備時間にはキャッシュの影響があるため、完全に同じcold条件の比較とは扱わない。

`walavideo-benchmark-components.py ROOT --binary BINARY` はfloat32の4部品を順次測り、両backendの入力ファイルのSHA-256一致も確認する。codec用には同じツールで `--samples 96000` の2秒版を、`walavideo-encoder-coreai`／`walavideo-encoder-coreml`、`walavideo-decoder-coreai`／`walavideo-decoder-coreml` へ作る。Core MLのstepは `walavideo-step-coreml`、T5は `walavideo-t5-coreml` に置く。

`pipeline` の参照値は `walavideo-reference-pipeline.py` で作る。`--speech` は48 kHz・モノラル・float32 WAV。`--source`, `--codec-source`, `--checkpoint`, `--text-model`, `--output ROOT/walavideo-pipeline` を渡す。通し実行は初回と継続3回を測る。`coreai` は全4部品をCore AI、`hybrid` はstepだけCore ML、`coreai-fp16`／`hybrid-fp16` はstepを各float16版へ置き換える検証条件。製品の設定や自動代替動作ではない。

`smoke` は55,394パラメーターの未学習モデルを使う別の検査。学習済みモデルでの分離や性能の証拠には使わない。little-endian・row-majorのfloat32／int32ファイルを使い、Swift側でも型・長さ・有限値・参照との一致を検査する。

## 権利と操作の範囲

SAMのコードと重みには[SAM License](https://github.com/facebookresearch/sam-audio/blob/bb4c6999d2677c7402360e426afc01ddfad6dce0/LICENSE)、T5とDAC-VAEのコードには各配布元の規約がある。変換によって規約や学習データの由来は変わらない。変換資産にも規約と出典を付ける。配布・学習データの権利処理をすべて確認したという記録ではない。

変換・比較ツール自体はUIを持たない。接続したエフェクトは、前段のPCMを受け取り、その段で分離・音量調整・再合成したPCMを次へ渡す。元の素材だけを使う専用経路でエフェクトの順番を変えない。


## SAM Audio Smallの変換資産

アプリ用のT5とDiTは上記の変換引数へ `--dynamic-text` を付け、`walavideo-text-dynamic`・`walavideo-step-dynamic` へ出力する。音声encoder／decoderは480000サンプルのCore AI float32版を使う。`walavideo-install-app-assets.py ROOT --destination DESTINATION` は4部品・tokenizer・規約・取得記録を別ディレクトリへまとめる。既存ディレクトリは上書きせず、取得・認証は行わない。
