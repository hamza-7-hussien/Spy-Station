import React, { useState, useEffect } from 'react';
import { dictionary, SUPPORTED_LANGUAGES } from '../translations';
import { Language } from '../types';
import { supabase } from '../supabase';
import { sound } from '../audio';
import { PWAInstallButton } from '../components/PWAInstallButton';
import { LanguageSelectorBar } from '../components/LanguageSelectorModal';
import { usePWAInstall } from '../hooks/usePWAInstall';
import { isValidUploadedImage } from '../utils/safeUrl';
import {
  Settings,
  Upload,
  Volume2,
  Globe,
  LogOut,
  Smartphone,
  User as UserIcon,
  Sparkles,
  Music,
  Check
} from 'lucide-react';

interface Props {
  lang: Language;
  userId: string;
  userName: string;
  userAvatar: string;
  onUpdateProfile: (name: string, avatar: string) => Promise<void>;
  onChangeLanguage: (l: Language) => void;
  onLogout: () => void;
  onToast: (msg: string, type?: 'normal' | 'danger' | 'success') => void;
}

// Curated Cyber & Space Avatar presets
const AVATAR_PRESETS = [
  { id: 'astro1', label: 'Astronaut', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=astro-alpha' },
  { id: 'alien1', label: 'Alien', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=alien-zeta' },
  { id: 'cyber1', label: 'Cyborg', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=cyber-v' },
  { id: 'robot1', label: 'Robot', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=neon-droid' },
  { id: 'cat1', label: 'Cosmic Cat', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=space-neko' },
  { id: 'spy1', label: 'Agent', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=secret-spy' },
  { id: 'pilot1', label: 'Commander', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=star-pilot' },
  { id: 'hacker1', label: 'Hacker', url: 'https://api.dicebear.com/7.x/bottts/svg?seed=matrix-ghost' },
];

/**
 * Resizes an image file to a compressed square avatar using HTML5 Canvas.
 * This guarantees 100% reliable image storage without relying on external bucket rules.
 */
function compressImageToDataUrl(file: File, maxSize = 256): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = e => {
      const img = new Image();
      img.onload = () => {
        const canvas = document.createElement('canvas');
        canvas.width = maxSize;
        canvas.height = maxSize;
        const ctx = canvas.getContext('2d');
        if (!ctx) {
          return resolve(e.target?.result as string);
        }

        // Center-crop into square
        const minDim = Math.min(img.width, img.height);
        const startX = (img.width - minDim) / 2;
        const startY = (img.height - minDim) / 2;

        ctx.drawImage(img, startX, startY, minDim, minDim, 0, 0, maxSize, maxSize);
        const webpDataUrl = canvas.toDataURL('image/webp', 0.82);
        const dataUrl = webpDataUrl.startsWith('data:image/webp')
          ? webpDataUrl
          : canvas.toDataURL('image/jpeg', 0.82);
        resolve(dataUrl);
      };
      img.onerror = reject;
      img.src = e.target?.result as string;
    };
    reader.onerror = reject;
    reader.readAsDataURL(file);
  });
}

export const SettingsTab: React.FC<Props> = ({
  lang,
  userId,
  userName,
  userAvatar,
  onUpdateProfile,
  onChangeLanguage,
  onLogout,
  onToast
}) => {
  const { isInstalled } = usePWAInstall();
  const [name, setName] = useState(userName);
  const [avatarUrl, setAvatarUrl] = useState(userAvatar);
  const [volume, setVolume] = useState(sound.getVolume());
  const [bgmVolume, setBgmVolume] = useState(sound.getBgmVolume());
  const [isBgmMuted, setIsBgmMuted] = useState(sound.isBgmMuted());
  const [uploading, setUploading] = useState(false);
  const t = dictionary[lang];

  // Sync state whenever props change
  useEffect(() => {
    setName(userName);
  }, [userName]);

  useEffect(() => {
    setAvatarUrl(userAvatar);
  }, [userAvatar]);

  const handleFileUpload = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;

    if (!isValidUploadedImage(file)) {
      e.target.value = '';
      return onToast(t.errPhotoUpload, 'danger');
    }

    setUploading(true);
    sound.triggerHaptic('light');

    try {
      // 1. Process client-side to a compressed 256x256 WebP/JPEG data url
      const compressedDataUrl = await compressImageToDataUrl(file, 256);
      setAvatarUrl(compressedDataUrl);

      // 2. Immediately save the compressed photo to user profile
      await onUpdateProfile(name.trim() || userName, compressedDataUrl);
      onToast(t.msgPhotoUploaded, 'success');

      // 3. Upload avatar to Supabase Storage bucket ('avatars') in background for CDN URL
      try {
        const cleanFileName = file.name.replace(/[^a-zA-Z0-9._-]/g, '_');
        const path = `${userId}/${Date.now()}_${cleanFileName}`;
        const { error: uploadErr } = await supabase.storage
          .from('avatars')
          .upload(path, file, { upsert: true, contentType: file.type });

        if (!uploadErr) {
          const { data: pubData } = supabase.storage.from('avatars').getPublicUrl(path);
          if (pubData?.publicUrl) {
            setAvatarUrl(pubData.publicUrl);
            await onUpdateProfile(name.trim() || userName, pubData.publicUrl);
          }
        }
      } catch (storageErr) {
        console.warn('Supabase storage upload skipped, kept data URL:', storageErr);
      }
    } catch (err) {
      console.error('Photo upload process failed:', err);
      onToast(t.errPhotoUpload, 'danger');
    } finally {
      setUploading(false);
      // reset file input
      e.target.value = '';
    }
  };

  const handleSelectPreset = async (presetUrl: string) => {
    sound.triggerHaptic('light');
    setAvatarUrl(presetUrl);
    try {
      await onUpdateProfile(name.trim() || userName, presetUrl);
      onToast(t.msgSettingsSaved, 'success');
    } catch {
      onToast(t.errActionFailed, 'danger');
    }
  };

  const handleVolumeChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const val = parseFloat(e.target.value);
    setVolume(val);
    sound.setVolume(val);
  };


  return (
    <div className="w-full max-w-xl mx-auto space-y-4 pb-24">
      <div className="p-6 rounded-3xl bg-slate-900 border border-sky-500/25 shadow-xl space-y-6 text-start">
        <h2 className="text-sm font-bold text-sky-400 text-center font-heading flex items-center justify-center gap-2">
          <Settings className="w-4 h-4" />
          <span>{t.settingsTitle}</span>
        </h2>

        {/* Avatar Section */}
        <div className="flex flex-col items-center gap-4">
          <div className="relative group">
            <img
              src={avatarUrl || `https://api.dicebear.com/7.x/bottts/svg?seed=agent`}
              alt="Avatar"
              decoding="async"
              className="w-24 h-24 rounded-full object-cover border-2 border-purple-400 shadow-[0_0_20px_rgba(192,132,252,0.4)] bg-slate-950"
              onError={e => {
                const target = e.target as HTMLImageElement;
                if (!target.dataset.fallbackApplied) {
                  target.dataset.fallbackApplied = 'true';
                  target.src = `https://api.dicebear.com/7.x/bottts/svg?seed=${userId || 'agent'}`;
                }
              }}
            />
            {uploading && (
              <div className="absolute inset-0 bg-slate-950/75 rounded-full flex items-center justify-center">
                <Sparkles className="w-6 h-6 text-sky-400 animate-spin" />
              </div>
            )}
          </div>

          <div className="w-full space-y-3">
            <label className="text-xs font-bold text-slate-400 block text-center">
              {t.lblUploadAvatar}
            </label>

            {/* File Upload Button */}
            <div className="flex gap-2">
              <label className="flex-1 py-3 px-4 rounded-2xl bg-gradient-to-r from-sky-500/20 to-indigo-500/20 border border-sky-400/40 hover:border-sky-400 text-sky-300 text-xs font-bold flex items-center justify-center gap-2 cursor-pointer transition shadow-md shadow-sky-500/10 active:scale-[0.98]">
                <Upload className="w-4 h-4 text-sky-400" />
                <span>
                  {uploading ? t.uploadingPhoto : t.uploadPhotoBtn}
                </span>
                <input
                  type="file"
                  accept="image/png,image/jpeg,image/webp,image/gif"
                  onChange={handleFileUpload}
                  disabled={uploading}
                  className="hidden"
                />
              </label>
            </div>

            {/* Presets Gallery */}
            <div className="space-y-1.5 pt-1">
              <span className="text-[11px] font-bold text-slate-400 block">
                {t.lblAvatarPresets}
              </span>
              <div className="grid grid-cols-4 sm:grid-cols-8 gap-2">
                {AVATAR_PRESETS.map(preset => {
                  const isSelected = avatarUrl === preset.url;
                  return (
                    <button
                      key={preset.id}
                      type="button"
                      onClick={() => handleSelectPreset(preset.url)}
                      title={preset.label}
                      className={`relative p-1 rounded-xl bg-slate-950/80 border transition hover:scale-105 cursor-pointer ${
                        isSelected
                          ? 'border-sky-400 shadow-[0_0_12px_rgba(56,189,248,0.5)] ring-1 ring-sky-400'
                          : 'border-slate-800 hover:border-sky-500/50'
                      }`}
                    >
                      <img
                        src={preset.url}
                        alt={preset.label}
                        loading="lazy"
                        decoding="async"
                        className="w-9 h-9 mx-auto rounded-lg object-cover"
                      />
                    </button>
                  );
                })}
              </div>
            </div>
          </div>
        </div>

        {/* Username */}
        <div className="space-y-1.5">
          <label className="text-xs font-bold text-slate-400 flex items-center gap-2">
            <UserIcon className="w-3.5 h-3.5 text-sky-400" />
            <span>{t.lblUsernamePlaceholder}</span>
          </label>
          <input
            type="text"
            value={name}
            onChange={e => setName(e.target.value)}
            onBlur={async () => {
              const clean = name.trim();
              if (clean && clean !== userName) {
                try {
                  await onUpdateProfile(clean, avatarUrl || userAvatar);
                  onToast(t.msgSettingsSaved, 'success');
                } catch {
                  onToast(t.errActionFailed, 'danger');
                }
              }
            }}
            onKeyDown={e => {
              if (e.key === 'Enter') {
                (e.target as HTMLInputElement).blur();
              }
            }}
            className="w-full py-3 px-4 rounded-2xl bg-slate-950/80 border border-sky-400/25 focus:border-sky-400 text-white text-sm outline-none transition"
          />
        </div>

        {/* Volume */}
        <div className="space-y-2 pt-2 border-t border-slate-800/60">
          <label className="text-xs font-bold text-slate-400 flex items-center justify-between">
            <span className="flex items-center gap-2">
              <Volume2 className="w-3.5 h-3.5 text-sky-400" />
              <span>{t.lblSound}</span>
            </span>
            <span className="font-mono text-sky-400 font-bold">
              {Math.round(volume * 100)}%
            </span>
          </label>
          <input
            type="range"
            min="0"
            max="1"
            step="0.05"
            value={volume}
            onChange={handleVolumeChange}
            className="w-full accent-sky-400 h-2 bg-slate-950 rounded-lg cursor-pointer"
          />
        </div>

        {/* Background Music Volume & Toggle */}
        <div className="space-y-2 pt-2 border-t border-slate-800/60">
          <label className="text-xs font-bold text-slate-400 flex items-center justify-between">
            <span className="flex items-center gap-2">
              <Music className="w-3.5 h-3.5 text-indigo-400" />
              <span>{t.bgmTitle}</span>
            </span>
            <button
              type="button"
              onClick={() => {
                const next = sound.toggleBgm();
                setIsBgmMuted(next);
              }}
              className={`px-2.5 py-0.5 rounded-full text-[10px] font-bold border transition cursor-pointer ${
                !isBgmMuted
                  ? 'bg-indigo-500/20 text-indigo-300 border-indigo-400/40'
                  : 'bg-slate-800 text-slate-400 border-slate-700'
              }`}
            >
              {!isBgmMuted ? t.bgmOn : t.bgmOff}
            </button>
          </label>
          <input
            type="range"
            min="0"
            max="1"
            step="0.05"
            value={bgmVolume}
            onChange={(e) => {
              const val = parseFloat(e.target.value);
              setBgmVolume(val);
              sound.setBgmVolume(val);
            }}
            className="w-full accent-indigo-400 h-2 bg-slate-950 rounded-lg cursor-pointer"
          />
        </div>

        {/* Language Selection: All 5 supported languages directly accessible */}
        <div className="space-y-2 pt-2 border-t border-slate-800/60">
          <label className="text-xs font-bold text-slate-400 flex items-center justify-between">
            <span className="flex items-center gap-2">
              <Globe className="w-3.5 h-3.5 text-sky-400" />
              <span>{t.lblLang || 'Language / اللغة:'}</span>
            </span>
            <span className="text-[10px] text-sky-400/80 font-mono font-bold uppercase">
              {SUPPORTED_LANGUAGES.find(l => l.code === lang)?.name}
            </span>
          </label>
          <div className="grid grid-cols-2 sm:grid-cols-3 gap-2">
            {SUPPORTED_LANGUAGES.map(item => {
              const isSelected = item.code === lang;
              return (
                <button
                  key={item.code}
                  type="button"
                  onClick={() => {
                    sound.playTone(520, 'sine', 0.1);
                    sound.triggerHaptic('light');
                    onChangeLanguage(item.code);
                  }}
                  className={`py-2 px-2.5 rounded-xl border text-xs font-bold transition flex items-center justify-between gap-1.5 cursor-pointer ${
                    isSelected
                      ? 'bg-gradient-to-r from-sky-400 to-indigo-500 text-slate-950 border-sky-300 shadow-md shadow-sky-500/20 font-black'
                      : 'bg-slate-950/70 border-slate-800 text-slate-300 hover:border-slate-700 hover:bg-slate-900'
                  }`}
                >
                  <span className="flex items-center gap-1.5 truncate">
                    <span className="text-base leading-none">{item.flag}</span>
                    <span className="truncate">{item.nativeName}</span>
                  </span>
                  {isSelected && <Check className="w-3.5 h-3.5 shrink-0 stroke-[3]" />}
                </button>
              );
            })}
          </div>
        </div>

        {/* App Installation Banner - only shown when not installed */}
        {!isInstalled && (
          <div className="p-4 rounded-2xl bg-gradient-to-br from-indigo-950/50 to-slate-950 border border-sky-400/30 space-y-3">
            <div className="flex items-center gap-2.5 text-sky-300 font-bold text-xs">
              <Smartphone className="w-4 h-4 text-sky-400" />
              <span>{t.installAppHeader}</span>
            </div>
            <PWAInstallButton lang={lang} variant="prominent" className="w-full" />
          </div>
        )}


        {/* Logout */}
        <button
          onClick={onLogout}
          className="w-full py-3.5 rounded-2xl bg-rose-600/20 hover:bg-rose-600/30 border border-rose-500/40 text-rose-300 font-bold text-sm flex items-center justify-center gap-2 transition cursor-pointer"
        >
          <LogOut className="w-4 h-4" />
          <span>{t.logout}</span>
        </button>
      </div>
    </div>
  );
};
