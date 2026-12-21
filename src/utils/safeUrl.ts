const SAFE_BASE64_IMAGE_RE = /^data:image\/(png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=]+$/i;
const ALLOWED_IMAGE_MIME_TYPES = new Set([
  'image/png',
  'image/jpeg',
  'image/webp',
  'image/gif'
]);

export const MAX_IMAGE_UPLOAD_BYTES = 5 * 1024 * 1024; // 5 MB

/**
 * Validates that a user-supplied image URL uses a safe scheme (https/http)
 * or a safe raster base64 data URI (blocking javascript:, data:text/html, and SVG scripts).
 */
export function isSafeImageUrl(url: string | undefined | null): boolean {
  if (!url) return true;
  const trimmed = url.trim();
  if (!trimmed) return true;
  if (trimmed.length > 2_000_000) return false;
  if (SAFE_BASE64_IMAGE_RE.test(trimmed)) return true;
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'https:' || parsed.protocol === 'http:';
  } catch {
    return false;
  }
}

export function sanitizeImageUrl(url: string | undefined | null, fallback = ''): string {
  if (!url) return fallback;
  const trimmed = url.trim();
  return isSafeImageUrl(trimmed) ? trimmed : fallback;
}

/**
 * Validates uploaded image files strictly by safe raster MIME types (no SVG) and size cap.
 */
export function isValidUploadedImage(file: File | undefined | null): file is File {
  if (!file) return false;
  if (!ALLOWED_IMAGE_MIME_TYPES.has(file.type.toLowerCase())) return false;
  if (file.size <= 0 || file.size > MAX_IMAGE_UPLOAD_BYTES) return false;
  return true;
}
