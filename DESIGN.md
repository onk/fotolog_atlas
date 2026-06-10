# Fotolog Atlas — Design Doc

## 概要

指定ディレクトリ以下の写真に AI でタグ付けし、Web UI で場所・タグを編集しながら検索できるローカルツール。

`location:安土 date:2026-05 城` のような構造化クエリで写真を絞り込める。

---

## 対象データ

- フォーマット: JPEG
- ディレクトリ構造: `YYYYMM/DD/YYYYMMDD_HHMMSS.jpg`（このツールが想定するファイル構造）
- 撮影日時はファイル名から取得する。EXIF の `DateTimeOriginal` がある場合はそちらを優先する
- GPS 情報がない場合は AI 推定 + 人手で Web UI から補完する

> 他の命名規則を使っている場合は `lib/fotolog_atlas/tagger.rb` の日時パース処理を調整してください。

---

## 機能要件

| 機能 | 手段 |
|------|------|
| インデックス作成 | CLI (`bin/index`) で一括 AI タグ付け |
| 構造化クエリ検索 | Web UI の検索窓から（`location:` `date:` `tag:` プレフィックス） |
| タグ・説明の閲覧 | Web UI（1 枚ずつページング） |
| 場所の指定・修正 | Web UI の地図（Leaflet + OSM）をクリック |
| AI タグの編集 | Web UI からインライン編集 |

CLI は `bin/index`（バッチ処理）のみ。検索・閲覧・編集はすべて Web UI で行う。

---

## アーキテクチャ

```
bin/index                        bin/server
    |                                |
    v                                v
lib/fotolog_atlas/tagger.rb    lib/app.rb (Sinatra)
    | Claude Vision (画像分析)    ├── GET  /              検索・一覧
    v                            ├── GET  /photos/:id    1 枚表示・編集
lib/fotolog_atlas/embedder.rb  ├── PUT  /photos/:id    タグ・場所を保存
    | OpenAI Embeddings API      ├── GET  /photos/:id/image  画像配信
    v                            └── GET  /search?q=...  JSON API（AJAX 用）
lib/fotolog_atlas/database.rb
    v
SQLite3
  ├── photos          メタデータ
  ├── photos_fts      FTS5（tag: 検索用）
  └── vec_photos      sqlite-vec（ベクトル検索用）
```

---

## データモデル

### `photos` テーブル

```sql
CREATE TABLE photos (
  id          INTEGER PRIMARY KEY,
  path        TEXT NOT NULL UNIQUE,   -- 絶対パス
  shot_at     TEXT,                   -- ISO8601 "2026-05-05 15:38:26"
  tags        TEXT,                   -- スペース区切りタグ（FTS 用）
  description TEXT,                   -- 日本語説明文
  location    TEXT,                   -- 地名テキスト（例: "安土城跡"）
  latitude    REAL,                   -- 緯度（地図ピン用）
  longitude   REAL,                   -- 経度（地図ピン用）
  scene       TEXT,                   -- シーン種別
  raw_json    TEXT,                   -- Claude の生レスポンス
  indexed_at  TEXT DEFAULT (datetime('now'))
);
```

`latitude` / `longitude` は地図クリック時に Nominatim（OSM 逆ジオコーディング）で取得した座標を保存する。
`location` は表示・検索用のテキスト地名。

### `photos_fts` 仮想テーブル（FTS5）

```sql
CREATE VIRTUAL TABLE photos_fts USING fts5(
  tags,                    -- photos.tags と同名にすることで content= のマッピングが成立する
  content = 'photos',      -- photos テーブルをコンテンツソースとして参照（二重管理しない）
  content_rowid = 'id',
  tokenize = 'trigram'
);
```

`tag:城` のような明示的なタグ検索にのみ使う。
「滋賀」→「安土」のような意味的検索はベクトル検索が担う。

FTS5 の `content=` は外部コンテンツテーブルのカラムを**カラム名の一致**で参照する。FTS 側のカラム名を `tags` にすることで `photos.tags` を直接索引でき、値の二重管理を避けられる。`photos` を INSERT/UPDATE/DELETE するたびに `photos_fts` も更新するトリガーが必要（FTS5 コンテンツテーブルの要件）。

### `vec_photos` 仮想テーブル（sqlite-vec）

```sql
CREATE VIRTUAL TABLE vec_photos USING vec0(
  embedding float[512]     -- tags + description を結合して埋め込んだベクトル
);
```

rowid は `photos.id` と対応する。

埋め込み対象: `tags + " " + description`（location は含めない。location はテキスト検索で対応）

**「滋賀で検索して安土ヒット」が成立する理由**: 埋め込みモデルは「安土」と「滋賀」が地理的に近い概念であることを知っているため、クエリベクトルと写真ベクトルのコサイン距離が小さくなる。

---

## AI タグ付け

### モデル選定

| 用途 | モデル | API |
|------|--------|-----|
| 画像分析（バッチ） | Claude Haiku 最新版（コスト優先） | Anthropic |
| テキスト埋め込み | `text-embedding-3-small`（`dimensions: 512` を指定して取得） | OpenAI |

Claude はタグ・説明の生成のみ。埋め込みは OpenAI Embeddings API を使う（Anthropic は現時点で Embeddings API を提供していない）。
使用するモデルは `ANTHROPIC_MODEL` 環境変数で上書き可能。

コスト試算（1,000 枚あたり）:
- 画像分析: ~$1.5（Claude Haiku）
- 埋め込み生成: ~$0.003（OpenAI、100 語 × 1,000 枚 ≒ 100K トークン）
- いずれも初回インデックス時のみ発生。差分更新時は未処理分のみ。

### タグ付けプロンプト（`lib/fotolog_atlas/tagger.rb`）

日本語での分析・説明を前提としている。

```
この写真を分析し、以下の JSON のみを返してください（説明不要）：
{
  "tags": ["タグ1", ...],      // 被写体・場所・季節・天気・雰囲気など 10〜20 個
  "description": "日本語での詳細な説明（2〜3 文）",
  "location": "推定撮影場所（特定できなければ null）",
  "scene": "シーン種別（風景/建物/人物/食べ物/動物/その他）"
}
```

---

## Web UI

### フレームワーク: Sinatra

- 軽量、設定ゼロで起動できる
- テンプレートは ERB（追加 gem 不要）

> **セキュリティ**: このツールは `localhost` での個人利用を前提としており、認証機能を持ちません。LAN や外部ネットワークに公開しないでください。

### 画面構成

#### `/` — 検索・一覧

```
┌─────────────────────────────────────────────────────┐
│  🔍 [location:安土 date:2026-05 城            ] 検索 │
│     location:  date:  tag:  （ヒント表示）           │
├─────────────────────────────────────────────────────┤
│  [写真] 2026-05-05  安土城跡  城 石垣 青空          │
│  [写真] 2026-05-05  安土城跡  城 石段 木漏れ日       │
│  ...                                                │
│  < 前へ  1/3  次へ >                                │
└─────────────────────────────────────────────────────┘
```

- 検索窓の下にクエリ構文ヒント（`location:` `date:` `tag:`）を表示
- 結果は 20 件ずつページング
- 各行クリックで `/photos/:id` へ

#### `/photos/:id` — 1 枚表示・編集

```
┌──────────────┬──────────────────────────────────────┐
│              │  📅 2026-05-05 15:38:26              │
│   [写真]      │  📍 [安土城跡              ] ← 入力  │
│              │  🗺  [地図: ピンがある場所]            │
│              │  （地図クリックで座標・地名を更新）    │
│              ├──────────────────────────────────────┤
│              │  説明:                               │
│              │  [石垣と木々に囲まれた城跡。...    ]  │
│              ├──────────────────────────────────────┤
│              │  タグ:                               │
│              │  [城] [石垣] [青空] [滋賀] [+追加]   │
│              ├──────────────────────────────────────┤
│              │  [保存]  [← 前の写真] [次の写真 →]   │
└──────────────┴──────────────────────────────────────┘
```

- 地図は Leaflet.js + OpenStreetMap（無料・API キー不要）
- 地図クリック → Nominatim で逆ジオコーディング → `location` テキストと座標を自動入力
- タグはクリックで削除、テキスト入力で追加
- 保存は `PUT /photos/:id`（JSON API）、非同期

### 地図・逆ジオコーディング（フロントエンド）

```javascript
map.on('click', async (e) => {
  const { lat, lng } = e.latlng
  const res = await fetch(
    `https://nominatim.openstreetmap.org/reverse?lat=${lat}&lon=${lng}&format=json&accept-language=ja`,
    { headers: { 'User-Agent': 'FotologAtlas/1.0' } }  // Nominatim 利用規約で必須
  )
  const data = await res.json()
  locationInput.value = data.display_name  // 地名テキストをセット
  latInput.value = lat
  lngInput.value = lng
  marker.setLatLng([lat, lng])
})
```

Nominatim の利用制限: 1 req/s、User-Agent 必須。地図クリック（人間操作）なので制限に引っかかることはない。

---

## クエリ構文

スペース区切りで複数条件を AND 結合する。

| 構文 | 検索手段 | 意味 | 例 |
|------|----------|------|----|
| `location:TEXT` | SQL LIKE | location フィールドに TEXT を含む | `location:安土` |
| `date:YYYY` | SQL LIKE | その年に撮影 | `date:2026` |
| `date:YYYY-MM` | SQL LIKE | その年月に撮影 | `date:2026-05` |
| `date:YYYY-MM-DD` | SQL LIKE | その日に撮影 | `date:2026-05-05` |
| `tag:TEXT` | FTS5 trigram | タグに TEXT を含む（完全一致寄り） | `tag:城` |
| `TEXT`（プレフィックスなし） | **ベクトル検索** | tags + description の意味的類似 | `滋賀` `夕暮れ` |

組み合わせ例:
- `location:安土 date:2026-05` → 2026 年 5 月に安土で撮影（SQL のみ）
- `滋賀 date:2026-05` → 2026 年 5 月の滋賀っぽい写真（ベクトル + 日付 SQL）
- `tag:城 location:京都` → 京都の城タグ写真（FTS + SQL）

**プレフィックスなし = ベクトル検索**にした理由:
`tag:城` は「城というタグが付いているはず」という確信がある場合に使う。
`滋賀` や `夕暮れ` のような曖昧な概念は埋め込み空間での近傍探索の方が適切。

### パース処理（`lib/query_parser.rb`）

Claude 不使用。Ruby のみで完結する。

```ruby
def parse(q)
  result = { location: nil, date: nil, tags: [], freetext: [] }
  q.split.each do |token|
    case token
    when /\Alocation:(.+)\z/ then result[:location] = $1
    when /\Adate:(\d{4}(?:-\d{2}(?:-\d{2})?)?)\z/ then result[:date] = $1
    when /\Atag:(.+)\z/      then result[:tags] << $1      # FTS5 で検索
    else                          result[:freetext] << token  # ベクトル検索
    end
  end
  result
end
```

### 検索手段への変換

```ruby
# location:安土 → SQL: location LIKE '%安土%'
# date:2026-05  → SQL: shot_at LIKE '2026-05%'
# tag:城        → FTS: photos_fts MATCH '城'  （result[:tags]）
# 滋賀          → ベクトル: embed("滋賀") で近傍探索  （result[:freetext]）
```

FTS 条件がある場合のみ `photos_fts` を rowid で JOIN する。ベクトル検索がある場合は先に `vec_photos` で `{ rowid => distance }` を取得し、SQL フィルタで絞り込んだ後 Ruby 側で distance 順にソートする。

---

## 検索フロー（Web）

クエリのトークン種別によって検索手段を使い分け、結果を AND で絞り込む。

### ケース 1: 構造化フィルタのみ `location:安土 date:2026-05`

```
query_parser → { location: "安土", date: "2026-05", tags: [], freetext: [] }
    |
    v（SQL のみ）
SELECT * FROM photos
WHERE location LIKE '%安土%'
  AND shot_at LIKE '2026-05%'
ORDER BY shot_at
```

### ケース 2: ベクトル検索あり `滋賀 date:2026-05`

```
query_parser → { location: nil, date: "2026-05", freetext: ["滋賀"], tags: [] }
    |
    v（"滋賀" を OpenAI で埋め込み）
query_vector = embed("滋賀")
    |
    v（sqlite-vec で近傍探索）
SELECT rowid, distance FROM vec_photos
WHERE embedding MATCH query_vector
ORDER BY distance LIMIT 100
    → distances = { 3 => 0.12, 7 => 0.18, 42 => 0.21, ... }  ← Ruby Hash で保持
    |
    v（候補を SQL で日付フィルタ）
SELECT id, path, shot_at, tags, description, location FROM photos
WHERE id IN (3, 7, 42, ...)
  AND shot_at LIKE '2026-05%'
    |
    v（Ruby 側で distance 順にソート）
results.sort_by { |r| distances[r[:id]] }
```

### ケース 3: ベクトル + tag: の組み合わせ `滋賀 tag:城`

```
ベクトル検索 → distances = { 3 => 0.12, 7 => 0.18, ... }
    ↓
FTS 検索 → fts_ids = [7, 42, 55, ...]
    ↓
積集合: candidate_ids = distances.keys & fts_ids  ← Ruby の配列演算
    ↓
SQL で photos を取得し、Ruby で distance 順にソート
```

---

## ディレクトリ構成

```
fotolog_atlas/
├── Gemfile
├── Gemfile.lock
├── DESIGN.md
├── .env.example       # 設定項目のテンプレート（リポジトリに含める）
├── .gitignore         # .env を除外
├── bin/
│   ├── index          # AI バッチインデックス（CLI）
│   └── server         # Web サーバ起動
├── lib/
│   └── fotolog_atlas/
│       ├── app.rb          # Sinatra アプリ
│       ├── database.rb     # SQLite3 接続・スキーマ・クエリ
│       ├── tagger.rb       # Claude Vision タグ付け
│       ├── embedder.rb     # OpenAI Embeddings API 呼び出し
│       ├── query_parser.rb # クエリ構文パーサ
│       └── searcher.rb     # 検索実行（ベクトル + SQL + FTS の組み合わせ）
└── views/
    ├── layout.erb
    ├── index.erb      # 検索・一覧
    └── photo.erb      # 1 枚表示・編集
```

## 設定

ローカル固有のパスは `.env` で管理する。`.env` は `.gitignore` に追加してリポジトリに含めない。

```sh
# .env.example（リポジトリに含める）
FOTOLOG_PHOTOS_DIR=        # 写真ディレクトリの絶対パス（必須）
FOTOLOG_DB_PATH=           # DB ファイルのパス（省略時: $HOME/.fotolog_atlas.db）
ANTHROPIC_API_KEY=         # Claude API キー
ANTHROPIC_MODEL=           # 使用モデル（省略時: Claude Haiku 最新版）
OPENAI_API_KEY=            # OpenAI Embeddings API キー
```

`bin/index` と `bin/server` の起動時に `.env` を読み込む（`dotenv` gem）。
`FOTOLOG_PHOTOS_DIR` が未設定の場合は起動時にエラーで終了する。

---

## 依存 gem

| gem | 用途 |
|-----|------|
| `sqlite3` | DB |
| `sqlite-vec` | SQLite ベクトル拡張（sqlite-vec） |
| `anthropic` | Claude Vision API（画像タグ付け） |
| `ruby-openai` | OpenAI Embeddings API（テキスト埋め込み） |
| `sinatra` | Web サーバ |
| `dotenv` | `.env` ファイルの読み込み |
| `base64` | 画像の base64 エンコード（Ruby 4 対応） |

外部 JS ライブラリ（CDN）: Leaflet.js

---

## 将来の拡張候補

- **一括場所指定**: グリッド表示で複数枚を選択 → 同一地点を一括割り当て
- **地図上で写真閲覧**: 撮影地点をマップ上にプロットして地図 UI で閲覧
- **サムネイルキャッシュ**: 表示速度向上のため縮小画像をキャッシュ
- **埋め込みモデルの切り替え**: Anthropic が Embeddings API を提供した場合、OpenAI から移行

---

## 確定した仕様

### `bin/index` の差分更新

- `path` が DB に既に存在するレコードはスキップする（差分更新）
- `--force` オプションを指定した場合は既存レコードも再タグ付けする（モデル切り替え時などに使用）
- 引数なしの場合は `FOTOLOG_PHOTOS_DIR` 全件を対象とし、未処理分のみ処理する

```sh
bin/index           # 未処理分のみインデックス
bin/index --force   # 全件を強制的に再タグ付け
```

### `/photos/:id` の前後ナビゲーション

- 検索クエリがある状態で遷移した場合: 検索結果内での前後
- 検索クエリなし（全件表示）で遷移した場合: `shot_at` 順での前後
- セッション等は不要。`/photos/:id?q=...` のようにクエリを URL パラメータとして引き回す

### freetext 複数トークンのベクトル検索

`滋賀 夕暮れ` のように freetext が複数ある場合は、スペースで結合して `"滋賀 夕暮れ"` として1回埋め込み・1回近傍探索する。

### 画像配信

`GET /photos/:id/image` でローカルファイルをそのまま配信する（サーバサイドリサイズなし）。
ブラウザ側で `max-width` 等の CSS によりリサイズする。

---

## 未解決の検討事項

1. **ベクトル検索の類似度しきい値**: 距離がどの値以下を「ヒット」とするか。写真数が少ない場合は上位 N 件固定でも良いかもしれない。実際に動かして調整する。

2. **埋め込みの再生成**: タグや description を手動編集した場合、埋め込みベクトルが古くなる。保存時に自動で再生成する。

3. **レート制限**: Haiku は Tier 1 で 50 RPM。インデックス時は 1.5 秒スリープを挟む。
