// Wire types from docs/api.md. Optional fields are omitted, never null.

export type LightKind = "panel" | "cob" | "tube" | "other";

export type Light = {
  id: string;
  name: string;
  model: string;
  kind: LightKind;
  rgb: boolean;
  gm: boolean;
  cctMinK: number;
  cctMaxK: number;
};

export type LightSetting = {
  lightId: string;
  power: boolean;
  mode: "cct" | "hsi";
  brightness: number;
  cctK?: number;
  gm?: number;
  hue?: number;
  saturation?: number;
};

export const ROLES = ["key", "fill", "back", "hair", "background", "practical", "accent", "unused"] as const;
export type Role = (typeof ROLES)[number];

export type Placement = {
  lightId: string;
  role: Role;
  position: string;
  modifier?: string;
  /** What the frame shows when this light alone is on and placed right. */
  lookFor?: string;
  map?: { x: number; y: number; aimDeg: number };
  setting: LightSetting;
};

export type CameraSettings = {
  iso?: number;
  shutterAngle?: number;
  whiteBalanceK?: number;
  tint?: number;
  aperture?: string;
  nd?: string;
};

export type Plan = {
  id: string;
  createdAt: string;
  lookTitle: string;
  summary: string;
  placements: Placement[];
  steps: string[];
  camera?: CameraSettings;
  cameraNote?: string;
  alternatives: { title: string; description: string }[];
  warnings: string[];
};

export type Refinement = {
  id: string;
  createdAt: string;
  assessment: string;
  adjustments: LightSetting[];
  physical: string[];
  camera?: CameraSettings;
  done: boolean;
};

export const GUIDE_STATUSES = ["move", "good", "cant_tell"] as const;
export type GuideStatus = (typeof GUIDE_STATUSES)[number];
export type GuideStep = "position" | "balance";

export type GuideTick = {
  status: GuideStatus;
  say: string;
  detail?: string;
  adjustments: LightSetting[];
};

/** What the phone measured on the frame (docs/api.md, "Measured side"). Numbers are 0..1. */
export type FrameMeasure = {
  face: boolean;
  left?: number;
  right?: number;
  top?: number;
  bottom?: number;
  lightLeft?: number;
  lightRight?: number;
  lightTop?: number;
  lightBottom?: number;
  clipped?: number;
  faceBox?: { x: number; y: number; w: number; h: number };
};

export type MediaKind = "photo" | "video" | "frame";
export type MediaSource = "phone" | "camera";

export type Media = { id: string; kind: MediaKind; createdAt: string; frames: number };

export type Session = {
  id: string;
  createdAt: string;
  name?: string;
  look?: string;
  lights: Light[];
  media: Media[];
  plan?: Plan;
  refinements: Refinement[];
};

/** What is stored on disk: the public session plus server-only bookkeeping. */
export type MediaRecord = Media & {
  source?: MediaSource;
  /** JPEG file names inside the session's media directory, in frame order. */
  files: string[];
};

export type SessionRecord = Omit<Session, "media"> & {
  media: MediaRecord[];
  /** The look and notes the current plan was made for (needed by refine). */
  planContext?: { look?: string; notes?: string; /** The scout media the plan was made from (absent = all). */ mediaIds?: string[] };
};
