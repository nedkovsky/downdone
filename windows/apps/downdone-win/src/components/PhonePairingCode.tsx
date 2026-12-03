import { useMemo } from 'react';
import qrcode from 'qrcode-generator';

export function usePhonePairingCode(url: string | null | undefined) {
  return useMemo(() => {
    if (!url) return null;
    const code = qrcode(0, 'M');
    code.addData(url);
    code.make();
    return code.createDataURL(5);
  }, [url]);
}
