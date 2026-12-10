// 軌道曲線 / Kido Curve v2 — TypeScript definitions

export type KidoPoint = [number, number] | { x: number; y: number };

export interface KidoOptions {
  /** 頂点列 / vertex list */
  points: KidoPoint[];
  /** 閉パスか(既定 true)/ closed path (default true) */
  closed?: boolean;
  /** 見かけの角丸半径。頂点ごとの配列も可 / apparent corner radius (per-vertex array allowed) */
  radius?: number | number[];
  /** スムージング 0..1(既定 0.6)。頂点ごとの配列も可 / smoothing 0..1 (default 0.6) */
  smoothing?: number | number[];
  /** 水的合流の帯域幅(既定 0.25)/ water-merge bandwidth */
  tension?: number;
  /** 分割密度(既定 10、4..64)/ sampling density per corner */
  resolution?: number;
  /**
   * contain(既定): 元の多角形から絶対にはみ出さず、非飽和の辺は元の辺に密着。
   * flow: 表面張力優勢+面積保存 — 半径を上げると閉図形は等面積の円へ、
   * 開パスは一本の滑らかな曲線へ漸近する(枠には収まらない)。
   * contain (default): never exceeds the source polygon, keeps edge contact.
   * flow: surface-tension dominant with area conservation — approaches the
   * equal-area circle / a single smooth curve as radius grows.
   */
  mode?: 'contain' | 'flow';
}

export type KidoCommand =
  | { type: 'M'; x: number; y: number }
  | { type: 'L'; x: number; y: number }
  | { type: 'C'; x1: number; y1: number; x2: number; y2: number; x: number; y: number }
  | { type: 'Z' };

export interface KidoSample {
  /** 外周パラメータ / perimeter parameter */
  u: number;
  x: number;
  y: number;
  /** 接線角 / tangent angle */
  tangent: number;
  /** 実弧長基準の符号付き曲率 / signed curvature w.r.t. arc length */
  kappa: number;
}

export interface KidoCornerInfo {
  /** 入力頂点インデックス / input vertex index */
  index: number;
  /** 符号付き回転角(正=左回り)/ signed turn angle */
  phi: number;
  radius: number;
  smoothing: number;
  /** 予算スケール係数 0..1 / budget scale factor */
  f: number;
  /** 山のサポート半幅(u 空間)/ bump support half-width */
  Deff: number;
  /** アペックスの実曲率半径 / actual curvature radius at apex */
  rhoEff: number;
  /** 曲線アペックス(頂点位置 u のサンプル)/ curve apex */
  apex: [number, number];
  /** この山の範囲内のサンプル / samples within this bump */
  samples: KidoSample[];
}

export interface KidoResult {
  /** SVG パス文字列 / SVG path data */
  svgPath: string;
  /** プラットフォーム非依存の描画コマンド / platform-neutral draw commands */
  commands: KidoCommand[];
  /** サンプル点列 / sampled outline points */
  polyline: [number, number][];
  /** 輪郭全体のサンプル(接線・曲率付き)/ whole-outline samples */
  samples: KidoSample[];
  /** コーナーごとの詳細 / per-corner details */
  corners: KidoCornerInfo[];
  closed: boolean;
}

/** 軌道曲線を生成する / generate a Kido Curve */
export function kidoCurve(options: KidoOptions): KidoResult;

/** C1 連続の多項式スムーズ最小値 / polynomial smooth minimum */
export function smin(a: number, b: number, k: number): number;

/** 単位バンプ較正(内部 API)/ unit-bump calibration (internal) */
export function unitBump(phi: number, s: number, N: number): {
  h: number; q: number; apexDist: number;
};

/** commands を SVG パス文字列へ / commands to SVG path data */
export function toSVGPath(commands: KidoCommand[], precision?: number): string;

export default kidoCurve;
