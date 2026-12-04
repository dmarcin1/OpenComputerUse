export type Vec2 = [x: number, y: number];
export type ElementRef = number | string; // Plain index (e.g. 21) or snapshot-locked token (e.g. "s3:21")
export type Direction = "up" | "down" | "left" | "right" | "u" | "d" | "l" | "r";
export type MouseButton = "left" | "right" | "middle" | "l" | "r" | "m";
export type SelectionType = "text" | "cursor_before" | "cursor_after";
export type PasteFormat = "text" | "md" | "html";
export type CoordinateSpace = "window" | "screen";
export type DeliveryMode = "background" | "foreground_transient" | "foreground";
export type ActionEffect = "confirmed" | "unverifiable" | "suspected_noop";

export interface ActionResult {
  ok: boolean;
  app?: string;
  action?: string;
  deliveryMode: string;
  effect: ActionEffect;
  detail?: string | null;
}

export interface ObservationOptions {
  emit?: boolean;
}

export interface StateOptions extends ObservationOptions {
  disableDiffing?: boolean;
  maxNodes?: number;
  noWait?: boolean;
}

export interface ScreenshotOptions extends ObservationOptions {
  annotate?: boolean;
  fullScreen?: boolean;
  maxWidth?: number;
  noWait?: boolean;
  saveOnly?: boolean;
}

export interface OCROptions extends ObservationOptions {
  region?: [x: number, y: number, width: number, height: number];
  languages?: string[];
  fullScreen?: boolean;
  noWait?: boolean;
}

export interface OCRItem {
  text: string;
  confidence: number;
  x: number;
  y: number;
  w: number;
  h: number;
  cx: number;
  cy: number;
}

export interface OCRResult {
  filepath: string;
  logicalWidth: number;
  logicalHeight: number;
  originX: number;
  originY: number;
  count: number;
  items: OCRItem[];
}

export interface ClickOptions {
  mouseButton?: MouseButton;
  clickCount?: number;
  key?: string;
  durationMs?: number;
  coordinateSpace?: CoordinateSpace;
  useAXPress?: boolean;
  background?: boolean;
  deliveryMode?: DeliveryMode;
  confirmDangerous?: boolean;
}

export interface HoverOptions {
  coordinateSpace?: CoordinateSpace;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface AppWindowInfo {
  windowId: number;
  title: string;
  bounds: { x: number; y: number; width: number; height: number };
  isMain: boolean;
  isFocused: boolean;
  isMinimized: boolean;
  isOnScreen: boolean;
  subrole: string;
}

export interface NativeBrowserTabInfo {
  browser: string;
  bundleId: string;
  family: "chromium" | "safari";
  windowId: string;
  windowIndex: number;
  tabIndex: number;
  mode: "normal" | "incognito" | string;
  active: boolean;
  title: string;
  url: string;
}

export interface NativeTabQuery {
  url?: string | RegExp;
  title?: string | RegExp;
  browser?: string;
  mode?: "normal" | "incognito";
  windowId?: string | number;
  tabIndex?: number;
  strictUrl?: boolean;
}

export interface NativeTabDomOptions {
  index?: number;
  matchText?: string;
  allowPointerEventsNone?: boolean;
}

export interface NativeTabFillOptions extends NativeTabDomOptions {
  blur?: boolean;
}

export interface NativeTabWaitOptions extends NativeTabDomOptions {
  timeoutMs?: number;
  intervalMs?: number;
  mode?: "selector" | "js";
}

export interface NativeTabTarget {
  readonly browser: string;
  readonly bundleId: string;
  readonly windowId: string;
  readonly tabIndex: number;
  readonly mode: string;
  readonly title: string;
  readonly url: string;
  getInfo(): Promise<NativeBrowserTabInfo>;
  eval<T = unknown>(jsCode: string): Promise<T>;
  click(selector: string, opts?: NativeTabDomOptions): Promise<{ clicked: boolean; text: string }>;
  hover(selector: string, opts?: NativeTabDomOptions): Promise<{ hovered: boolean; text: string }>;
  fill(selector: string, value: string, opts?: NativeTabFillOptions): Promise<{ filled: boolean; value: string }>;
  getText(selector?: string): Promise<string>;
  waitFor(selectorOrPredicate: string, opts?: NativeTabWaitOptions): Promise<{ found: boolean; result: unknown }>;
  navigate(url: string): Promise<void>;
  reload(): Promise<void>;
  focus(): Promise<void>;
}

export interface DragOptions {
  durationMs?: number;
  steps?: number;
  coordinateSpace?: CoordinateSpace;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface ScrollOptions {
  pages?: number;
  pixels?: number;
  coordinateSpace?: CoordinateSpace;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface PasteOptions {
  format?: PasteFormat;
  restoreClipboard?: boolean;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface PressKeyOptions {
  durationMs?: number;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface SelectTextOptions {
  prefix?: string;
  suffix?: string;
  selectionType?: SelectionType;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface TypeTextOptions {
  elementIndex?: number;
  elementToken?: string;
  background?: boolean;
  deliveryMode?: DeliveryMode;
}

export interface WindowInfo {
  id: number;
  title: string;
  x: number;
  y: number;
  width: number;
  height: number;
  isOnScreen: boolean;
}

export interface AppInfo {
  id: string;
  displayName: string;
  path: string | null;
  isRunning: boolean;
  isFrontmost: boolean;
  pid?: number;
  windows: WindowInfo[];
}

export interface ScreenshotMetadata {
  filepath: string;
  url: string;
  width: number;
  height: number;
  logicalWidth: number;
  logicalHeight: number;
  scaleFactor: number;
  originX: number;
  originY: number;
  mimeType: string;
}

export interface NativeAppStateResponse {
  app: string;
  displayName: string;
  snapshotId?: string;
  windowId?: number | null;
  windowCount?: number;
  windowTitle: string;
  windowBounds: { x: number; y: number; width: number; height: number };
  text: string;
  isDiff: boolean;
  nodeCount: number;
  truncated: boolean;
  observedUrl: string | null;
  screenshot: ScreenshotMetadata | null;
}

export interface NativePingResponse {
  serverApiVersion: string;
  version?: string;
  pid: number;
  binaryPath?: string;
  permissions: {
    accessibility: boolean;
    screenRecording: boolean;
  };
  touchIdAvailable?: boolean;
  policyMode: string;
  controlling: boolean;
  currentApp: string | null;
  socketPath: string;
}

export interface PolicySnapshot {
  mode: "prompt" | "allow_all" | "allowlist";
  authRequired: boolean;
  allowedBundleIds: string[];
  deniedBundleIds: string[];
  sessionApprovedBundleIds: string[];
  policyPath: string;
}

export interface EmittedImage {
  base64: string;
  mimeType: string;
  label?: string;
  filepath?: string;
}

export interface ReplExecOptions {
  timeoutMs?: number;
  saveImagesOnly?: boolean;
  fullOutput?: boolean;
}

export interface ReplExecResult {
  text: string;
  images: EmittedImage[];
  savedImages: Array<{ filepath: string; label?: string }>;
  durationMs: number;
  isError: boolean;
}

export interface AppTarget {
  readonly id: string;
  readonly displayName: string;
  readonly windowId: number | null;
  listWindows(options?: ObservationOptions): Promise<AppWindowInfo[]>;
  window(windowIdOrTitle: number | string): Promise<AppTarget>;
  getAXState(options?: StateOptions): Promise<string>;
  getScreenshot(options?: ScreenshotOptions): Promise<Uint8Array>;
  getAXStateAndScreenshot(
    options?: StateOptions & ScreenshotOptions
  ): Promise<{ state: string; screenshot: Uint8Array; metadata: ScreenshotMetadata }>;
  ocr(options?: OCROptions): Promise<OCRResult>;
  click(target: ElementRef | Vec2, options?: ClickOptions): Promise<ActionResult>;
  hover(target: ElementRef | Vec2, options?: HoverOptions): Promise<ActionResult>;
  drag(from: Vec2, to: Vec2, options?: DragOptions): Promise<ActionResult>;
  scroll(
    target: ElementRef | Vec2,
    direction: Direction,
    distance?: number | ScrollOptions
  ): Promise<ActionResult>;
  setValue(
    element: ElementRef,
    value: string,
    opts?: { background?: boolean; deliveryMode?: DeliveryMode }
  ): Promise<ActionResult>;
  selectText(element: ElementRef, text: string, options?: SelectTextOptions): Promise<ActionResult>;
  performSecondaryAction(
    element: ElementRef,
    action: string,
    opts?: { background?: boolean; deliveryMode?: DeliveryMode; confirmDangerous?: boolean }
  ): Promise<ActionResult>;
  paste(text: string, options?: PasteOptions): Promise<ActionResult>;
  typeText(text: string, elementOrOpts?: ElementRef | TypeTextOptions): Promise<ActionResult>;
  pressKey(key: string, options?: PressKeyOptions): Promise<ActionResult>;
}

export interface BrowserInfo {
  id: string;
  name: string;
  type: "cdp" | "playwright";
  tabs: BrowserTabInfo[];
}

export interface BrowserTabInfo {
  id: string;
  browserId: string;
  title: string;
  url: string;
}

export interface TabTarget {
  readonly id: string;
  readonly browserId: string;
  getAXState(options?: ObservationOptions): Promise<string>;
  getScreenshot(options?: ObservationOptions): Promise<Uint8Array>;
  goto(url: string): Promise<void>;
  back(): Promise<void>;
  forward(): Promise<void>;
  reload(): Promise<void>;
  close(): Promise<void>;
  click(selectorOrPoint: string | Vec2): Promise<void>;
  fill(selector: string, value: string): Promise<void>;
  pressKey(key: string): Promise<void>;
  evaluate<T = unknown>(fnOrExpr: string | ((...args: any[]) => T), ...args: any[]): Promise<T>;
  readonly page: unknown;
}

export interface CuaInventory {
  apps: AppInfo[];
  browsers: BrowserInfo[];
  permissions: {
    accessibility: boolean;
    screenRecording: boolean;
  };
  errors?: string[];
}
