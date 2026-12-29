export interface SpaceCatalog {
  revision: string;
  space: { title: string; preferred_view: 'board' | 'list' };
  items: Array<Record<string, unknown> & { item_id: string }>;
  catalog_version?: 2;
  zone_commands_version?: 1;
  cursor_version?: 1;
  drag_version?: 1;
  zone_drag_version?: 1;
  file_status_version?: 1;
  transfer_control_version?: 1;
  direct_link_version?: 1;
  space_id?: string;
  access_generation?: string;
  zones: Array<{
    zone_id: string;
    title: string;
    revision: string;
    board_x: number;
    board_y: number;
    board_width: number;
    board_height: number;
    board_z_index: number;
  }>;
}

export function createCatalogReader(
  send: (frame: Uint8Array<ArrayBuffer>) => void, publish: (snapshot: SpaceCatalog) => void,
  spaceId?: string, maxFrameBytes?: number,
): {
  currentItem(item: SpaceCatalog['items'][number]): boolean;
  currentCatalog(): SpaceCatalog | undefined;
  canSendZoneCommands(): boolean;
  refresh(): void;
  read(data: unknown): unknown;
};
