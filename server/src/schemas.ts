// JSON schemas sent as `output_config.format` so the model's reply is schema-shaped.
// Structured outputs do not support numeric ranges or string lengths; those are enforced by
// clamp.ts afterwards. Optional values are expressed as nullable and dropped when null.
// The schemas are constant (no per-request enums) so the API's compiled-schema cache is reused.

const nullable = (schema: object) => ({ anyOf: [schema, { type: "null" }] });

const setting = {
  type: "object",
  properties: {
    lightId: { type: "string", description: "The id of the light from the inventory, copied exactly." },
    power: { type: "boolean" },
    mode: { type: "string", enum: ["cct", "hsi"] },
    brightness: { type: "integer", description: "0-100 percent." },
    cctK: nullable({ type: "integer", description: "Kelvin, mode cct only, inside the light's range." }),
    gm: nullable({ type: "integer", description: "-50 (green) to +50 (magenta), mode cct, only for lights with gm." }),
    hue: nullable({ type: "integer", description: "0-360 degrees, mode hsi only, only for rgb lights." }),
    saturation: nullable({ type: "integer", description: "0-100, mode hsi only." }),
  },
  required: ["lightId", "power", "mode", "brightness", "cctK", "gm", "hue", "saturation"],
  additionalProperties: false,
};

const camera = nullable({
  type: "object",
  properties: {
    iso: nullable({ type: "integer" }),
    shutterAngle: nullable({ type: "number" }),
    whiteBalanceK: nullable({ type: "integer" }),
    tint: nullable({ type: "integer" }),
    aperture: nullable({ type: "string", description: "e.g. \"f/2.8\"" }),
    nd: nullable({ type: "string", description: "e.g. \"0.6 (2 stops)\" or \"none\"" }),
  },
  required: ["iso", "shutterAngle", "whiteBalanceK", "tint", "aperture", "nd"],
  additionalProperties: false,
});

export const PLAN_SCHEMA = {
  type: "object",
  properties: {
    lookTitle: { type: "string" },
    summary: { type: "string" },
    placements: {
      type: "array",
      items: {
        type: "object",
        properties: {
          lightId: { type: "string" },
          role: { type: "string", enum: ["key", "fill", "back", "hair", "background", "practical", "accent", "unused"] },
          position: { type: "string" },
          modifier: nullable({ type: "string" }),
          lookFor: nullable({ type: "string" }),
          map: nullable({
            type: "object",
            properties: { x: { type: "number" }, y: { type: "number" }, aimDeg: { type: "number" } },
            required: ["x", "y", "aimDeg"],
            additionalProperties: false,
          }),
          setting,
        },
        required: ["lightId", "role", "position", "modifier", "lookFor", "map", "setting"],
        additionalProperties: false,
      },
    },
    steps: { type: "array", items: { type: "string" } },
    camera,
    cameraNote: nullable({ type: "string" }),
    alternatives: {
      type: "array",
      items: {
        type: "object",
        properties: { title: { type: "string" }, description: { type: "string" } },
        required: ["title", "description"],
        additionalProperties: false,
      },
    },
    warnings: { type: "array", items: { type: "string" } },
  },
  required: ["lookTitle", "summary", "placements", "steps", "camera", "cameraNote", "alternatives", "warnings"],
  additionalProperties: false,
};

export const REFINEMENT_SCHEMA = {
  type: "object",
  properties: {
    assessment: { type: "string" },
    adjustments: { type: "array", items: setting },
    physical: { type: "array", items: { type: "string" } },
    camera,
    done: { type: "boolean" },
  },
  required: ["assessment", "adjustments", "physical", "camera", "done"],
  additionalProperties: false,
};

export const GUIDE_SCHEMA = {
  type: "object",
  properties: {
    // detail comes first: with thinking off, writing down what the frame shows (which side is
    // bright) before choosing status and say is what keeps left and right straight.
    brightSide: { type: "string", enum: ["left of picture", "right of picture", "even", "no face"], description: "Which half of the face, as it appears in the picture, is brighter. Decide from the pixels alone, before you think about the plan." },
    detail: { type: "string", description: "One sentence for the screen, written first: which side of the face is bright (camera-left = left of the picture), where the nose shadow falls, and so what to do." },
    status: { type: "string", enum: ["move", "good", "cant_tell"] },
    say: { type: "string", description: "Spoken aloud: one action, 12 words max." },
    adjustments: { type: "array", items: setting },
  },
  required: ["brightSide", "detail", "status", "say", "adjustments"],
  additionalProperties: false,
};

/**
 * The guide answer when the phone measured which side is lit: no `brightSide` (the model must not
 * guess a side that is already known); `detail` starts from the measured fact instead.
 */
export const GUIDE_SCHEMA_MEASURED = {
  type: "object",
  properties: {
    detail: { type: "string", description: "One sentence for the screen, written first: start from the MEASURED side given in the request (never contradict it), then where the nose shadow falls and the height, and so what to do." },
    status: GUIDE_SCHEMA.properties.status,
    say: GUIDE_SCHEMA.properties.say,
    adjustments: GUIDE_SCHEMA.properties.adjustments,
  },
  required: ["detail", "status", "say", "adjustments"],
  additionalProperties: false,
};
