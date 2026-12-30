export interface CanvasPoint { x: number; y: number }
export interface CanvasViewport { width: number; height: number }
export interface CanvasBounds extends CanvasPoint { width: number; height: number; empty: boolean }
export interface CanvasFit extends CanvasPoint { scale: number; bounds: CanvasBounds }
export interface CanvasRow {
  item_id?: string;
  zone_id?: string;
  deleted?: boolean;
  board_z_index?: number;
  z_index?: number;
  board_x?: number;
  board_y?: number;
  board_width?: number;
  board_height?: number;
}
export interface CanvasCatalog { revision: string; space_id?: string; items: CanvasRow[]; zones: CanvasRow[] }
export interface CanvasCommand {
  action: 'create_item' | 'arrange';
  item_id?: string;
  kind?: 'file' | 'note' | 'link';
  title?: string;
  text?: string;
  url?: string;
  file_ref?: unknown;
  media_type?: string;
  is_snapshot?: boolean;
  board_x?: number;
  board_y?: number;
  board_width?: number;
  board_height?: number;
  base_catalog_revision?: string;
  placements?: Array<{ item_id?: string; zone_id?: string; x: number; y: number }>;
}
export interface CanvasStorageAdapter {
  /** Registers a user-selected file with managed storage without changing its source. */
  registerFile(file: File): Promise<unknown>;
  /** Stores a user-selected image snapshot and returns a managed reference. */
  storeSnapshot(image: Blob): Promise<unknown>;
  /** Releases a managed reference if the corresponding command was not committed. */
  releaseFile?(fileRef: unknown): void | Promise<void>;
}
export interface SpaceCanvasCommands {
  insertFile(file: File, at: CanvasPoint): Promise<CanvasCommand>;
  insertFiles(files: Iterable<File>, at: CanvasPoint): Promise<CanvasCommand[]>;
  dropFiles(files: Iterable<File>, at: CanvasPoint): Promise<CanvasCommand[]>;
  pasteFiles(files: Iterable<File>, at: CanvasPoint): Promise<CanvasCommand[]>;
  insertText(text: string, at: CanvasPoint): Promise<CanvasCommand>;
  pasteText(text: string, at: CanvasPoint): Promise<CanvasCommand>;
  dropText(text: string, at: CanvasPoint): Promise<CanvasCommand>;
  insertUrl(url: string, at: CanvasPoint): Promise<CanvasCommand>;
  pasteUrl(url: string, at: CanvasPoint): Promise<CanvasCommand>;
  dropUrl(url: string, at: CanvasPoint): Promise<CanvasCommand>;
  insertImage(image: Blob, at: CanvasPoint): Promise<CanvasCommand>;
  pasteImage(image: Blob, at: CanvasPoint): Promise<CanvasCommand>;
  dropImage(image: Blob, at: CanvasPoint): Promise<CanvasCommand>;
  fit(viewport: CanvasViewport, padding?: number): CanvasFit;
  arrange(): Promise<CanvasCommand>;
}
export function canvasBounds(catalog: CanvasCatalog): CanvasBounds;
export function fitCanvas(catalog: CanvasCatalog, viewport: CanvasViewport, padding?: number): CanvasFit;
export function createSpaceCanvasCommands(options: {
  getCatalog: () => CanvasCatalog | undefined;
  storage: CanvasStorageAdapter;
  commit: (command: CanvasCommand) => void | Promise<void>;
  id?: () => string;
}): SpaceCanvasCommands;
