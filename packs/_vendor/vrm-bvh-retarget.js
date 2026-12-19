/**
 * AGY-Pet Universal 3D Animation Loader & Retargeting Engine
 * - Native .vrma -> VRM 0.x / 1.0 via VRMAnimationLoaderPlugin + createVRMAnimationClip
 * - Motion-capture .bvh -> VRM 0.x / 1.0 normalized humanoid bones (zero in-place mutation,
 *   automatic T-pose bind-frame lead-in trimming, leg-proportion vertical scaling,
 *   and horizontal drift lock to keep desktop pets centered in frame)
 * - Generic .glb fallback (Tripo / Hunyuan3D / Mixamo / Blender embedded gltf.animations
 *   discovery + generic rig bone auto-detection for 60fps procedural motion)
 */

import * as THREE from './three.module.min.js';
import { GLTFLoader } from './GLTFLoader.js';
import { FBXLoader } from './FBXLoader.js';
import { BVHLoader } from './BVHLoader.js';
import {
  VRMAnimationLoaderPlugin,
  VRMLookAtQuaternionProxy,
  createVRMAnimationClip
} from './three-vrm-animation.module.min.js';

// Canonical VRM Humanoid bone names
export const VRM_HUMANOID_BONES = [
  'hips', 'spine', 'chest', 'upperChest', 'neck', 'head',
  'leftEye', 'rightEye', 'jaw',
  'leftUpperLeg', 'leftLowerLeg', 'leftFoot', 'leftToes',
  'rightUpperLeg', 'rightLowerLeg', 'rightFoot', 'rightToes',
  'leftShoulder', 'leftUpperArm', 'leftLowerArm', 'leftHand',
  'rightShoulder', 'rightUpperArm', 'rightLowerArm', 'rightHand',
  'leftThumbMetacarpal', 'leftThumbProximal', 'leftThumbDistal',
  'leftIndexProximal', 'leftIndexIntermediate', 'leftIndexDistal',
  'leftMiddleProximal', 'leftMiddleIntermediate', 'leftMiddleDistal',
  'leftRingProximal', 'leftRingIntermediate', 'leftRingDistal',
  'leftLittleProximal', 'leftLittleIntermediate', 'leftLittleDistal',
  'rightThumbMetacarpal', 'rightThumbProximal', 'rightThumbDistal',
  'rightIndexProximal', 'rightIndexIntermediate', 'rightIndexDistal',
  'rightMiddleProximal', 'rightMiddleIntermediate', 'rightMiddleDistal',
  'rightRingProximal', 'rightRingIntermediate', 'rightRingDistal',
  'rightLittleProximal', 'rightLittleIntermediate', 'rightLittleDistal'
];

const CANONICAL_BONE_LOOKUP = new Map();
for (const b of VRM_HUMANOID_BONES) {
  CANONICAL_BONE_LOOKUP.set(b, b);
  CANONICAL_BONE_LOOKUP.set(b.toLowerCase(), b);
}

// Mixamo & common Hunyuan3D/AutoRigging/Blender/3dsMax-Bip001/Tripo/UE/CC bone name aliases -> VRM humanoid bone names
const BONE_ALIAS_MAP = {
  mixamorighips: 'hips',
  pelvis: 'hips',
  hip: 'hips',
  root_hips: 'hips',
  roothips: 'hips',
  waist: 'hips',
  cog: 'hips',
  bip001_pelvis: 'hips',
  bip001pelvis: 'hips',
  bip01_pelvis: 'hips',
  bip01pelvis: 'hips',

  mixamorigspine: 'spine',
  spine01: 'spine',
  spine_01: 'spine',
  spine_1: 'spine',
  bip001_spine: 'spine',
  bip001spine: 'spine',
  bip01_spine: 'spine',

  mixamorigspine1: 'chest',
  spine1: 'chest',
  spine02: 'chest',
  spine_02: 'chest',
  spine_2: 'chest',
  chest_01: 'chest',
  bip001_spine1: 'chest',
  bip001spine1: 'chest',
  bip01_spine1: 'chest',

  mixamorigspine2: 'upperChest',
  spine2: 'upperChest',
  spine03: 'upperChest',
  spine_03: 'upperChest',
  spine_3: 'upperChest',
  spine04: 'upperChest',
  spine_04: 'upperChest',
  upper_chest: 'upperChest',
  bip001_spine2: 'upperChest',
  bip001spine2: 'upperChest',
  bip01_spine2: 'upperChest',

  mixamorigneck: 'neck',
  neck_01: 'neck',
  neck01: 'neck',
  neck1: 'neck',
  necktwist01: 'neck',
  bip001_neck: 'neck',
  bip001neck: 'neck',
  bip01_neck: 'neck',

  mixamorighead: 'head',
  head_01: 'head',
  head01: 'head',
  head1: 'head',
  bip001_head: 'head',
  bip001head: 'head',
  bip01_head: 'head',

  mixamorigleftshoulder: 'leftShoulder',
  clavicle_l: 'leftShoulder',
  l_clavicle: 'leftShoulder',
  left_clavicle: 'leftShoulder',
  leftclavicle: 'leftShoulder',
  shoulder_l: 'leftShoulder',
  l_shoulder: 'leftShoulder',
  left_shoulder: 'leftShoulder',

  mixamorigleftarm: 'leftUpperArm',
  upperarm_l: 'leftUpperArm',
  upper_arm_l: 'leftUpperArm',
  l_upperarm: 'leftUpperArm',
  l_upper_arm: 'leftUpperArm',
  left_upper_arm: 'leftUpperArm',
  leftarm: 'leftUpperArm',
  left_arm: 'leftUpperArm',
  l_arm: 'leftUpperArm',
  arm_l: 'leftUpperArm',

  mixamorigleftforearm: 'leftLowerArm',
  lowerarm_l: 'leftLowerArm',
  lower_arm_l: 'leftLowerArm',
  l_lowerarm: 'leftLowerArm',
  l_lower_arm: 'leftLowerArm',
  left_lower_arm: 'leftLowerArm',
  forearm_l: 'leftLowerArm',
  l_forearm: 'leftLowerArm',
  leftforearm: 'leftLowerArm',
  left_forearm: 'leftLowerArm',

  mixamoriglefthand: 'leftHand',
  hand_l: 'leftHand',
  l_hand: 'leftHand',
  left_hand: 'leftHand',
  wrist_l: 'leftHand',
  l_wrist: 'leftHand',
  leftwrist: 'leftHand',

  mixamorigrightshoulder: 'rightShoulder',
  clavicle_r: 'rightShoulder',
  r_clavicle: 'rightShoulder',
  right_clavicle: 'rightShoulder',
  rightclavicle: 'rightShoulder',
  shoulder_r: 'rightShoulder',
  r_shoulder: 'rightShoulder',
  right_shoulder: 'rightShoulder',

  mixamorigrightarm: 'rightUpperArm',
  upperarm_r: 'rightUpperArm',
  upper_arm_r: 'rightUpperArm',
  r_upperarm: 'rightUpperArm',
  r_upper_arm: 'rightUpperArm',
  right_upper_arm: 'rightUpperArm',
  rightarm: 'rightUpperArm',
  right_arm: 'rightUpperArm',
  r_arm: 'rightUpperArm',
  arm_r: 'rightUpperArm',

  mixamorigrightforearm: 'rightLowerArm',
  lowerarm_r: 'rightLowerArm',
  lower_arm_r: 'rightLowerArm',
  r_lowerarm: 'rightLowerArm',
  r_lower_arm: 'rightLowerArm',
  right_lower_arm: 'rightLowerArm',
  forearm_r: 'rightLowerArm',
  r_forearm: 'rightLowerArm',
  rightforearm: 'rightLowerArm',
  right_forearm: 'rightLowerArm',

  mixamorigrighthand: 'rightHand',
  hand_r: 'rightHand',
  r_hand: 'rightHand',
  right_hand: 'rightHand',
  wrist_r: 'rightHand',
  r_wrist: 'rightHand',
  rightwrist: 'rightHand',

  mixamorigleftupleg: 'leftUpperLeg',
  leftupleg: 'leftUpperLeg',
  left_up_leg: 'leftUpperLeg',
  left_upper_leg: 'leftUpperLeg',
  l_upperleg: 'leftUpperLeg',
  l_upper_leg: 'leftUpperLeg',
  l_upleg: 'leftUpperLeg',
  thigh_l: 'leftUpperLeg',
  l_thigh: 'leftUpperLeg',
  left_thigh: 'leftUpperLeg',
  leftthigh: 'leftUpperLeg',
  upleg_l: 'leftUpperLeg',

  mixamorigleftleg: 'leftLowerLeg',
  leftleg: 'leftLowerLeg',
  left_leg: 'leftLowerLeg',
  left_lower_leg: 'leftLowerLeg',
  l_lowerleg: 'leftLowerLeg',
  l_lower_leg: 'leftLowerLeg',
  lowerleg_l: 'leftLowerLeg',
  l_leg: 'leftLowerLeg',
  leg_l: 'leftLowerLeg',
  calf_l: 'leftLowerLeg',
  shin_l: 'leftLowerLeg',
  l_calf: 'leftLowerLeg',
  l_shin: 'leftLowerLeg',
  left_calf: 'leftLowerLeg',
  leftcalf: 'leftLowerLeg',
  leftshin: 'leftLowerLeg',

  mixamorigleftfoot: 'leftFoot',
  foot_l: 'leftFoot',
  l_foot: 'leftFoot',
  left_foot: 'leftFoot',
  ankle_l: 'leftFoot',
  l_ankle: 'leftFoot',
  leftankle: 'leftFoot',

  mixamoriglefttoebase: 'leftToes',
  lefttoebase: 'leftToes',
  left_toe_base: 'leftToes',
  l_toebase: 'leftToes',
  l_toe: 'leftToes',
  l_toe0: 'leftToes',
  toe0_l: 'leftToes',
  ball_l: 'leftToes',
  l_ball: 'leftToes',
  toe_l: 'leftToes',

  mixamorigrightupleg: 'rightUpperLeg',
  rightupleg: 'rightUpperLeg',
  right_up_leg: 'rightUpperLeg',
  right_upper_leg: 'rightUpperLeg',
  r_upperleg: 'rightUpperLeg',
  r_upper_leg: 'rightUpperLeg',
  r_upleg: 'rightUpperLeg',
  thigh_r: 'rightUpperLeg',
  r_thigh: 'rightUpperLeg',
  right_thigh: 'rightUpperLeg',
  rightthigh: 'rightUpperLeg',
  upleg_r: 'rightUpperLeg',

  mixamorigrightleg: 'rightLowerLeg',
  rightleg: 'rightLowerLeg',
  right_leg: 'rightLowerLeg',
  right_lower_leg: 'rightLowerLeg',
  r_lowerleg: 'rightLowerLeg',
  r_lower_leg: 'rightLowerLeg',
  lowerleg_r: 'rightLowerLeg',
  r_leg: 'rightLowerLeg',
  leg_r: 'rightLowerLeg',
  calf_r: 'rightLowerLeg',
  shin_r: 'rightLowerLeg',
  r_calf: 'rightLowerLeg',
  r_shin: 'rightLowerLeg',
  right_calf: 'rightLowerLeg',
  rightcalf: 'rightLowerLeg',
  rightshin: 'rightLowerLeg',

  mixamorigrightfoot: 'rightFoot',
  foot_r: 'rightFoot',
  r_foot: 'rightFoot',
  right_foot: 'rightFoot',
  ankle_r: 'rightFoot',
  r_ankle: 'rightFoot',
  rightankle: 'rightFoot',

  mixamorigrighttoebase: 'rightToes',
  righttoebase: 'rightToes',
  right_toe_base: 'rightToes',
  r_toebase: 'rightToes',
  r_toe: 'rightToes',
  r_toe0: 'rightToes',
  toe0_r: 'rightToes',
  ball_r: 'rightToes',
  r_ball: 'rightToes',
  toe_r: 'rightToes',

  mixamoriglefthandthumb1: 'leftThumbMetacarpal',
  mixamoriglefthandthumb2: 'leftThumbProximal',
  mixamoriglefthandthumb3: 'leftThumbDistal',
  mixamoriglefthandindex1: 'leftIndexProximal',
  mixamoriglefthandindex2: 'leftIndexIntermediate',
  mixamoriglefthandindex3: 'leftIndexDistal',
  mixamoriglefthandmiddle1: 'leftMiddleProximal',
  mixamoriglefthandmiddle2: 'leftMiddleIntermediate',
  mixamoriglefthandmiddle3: 'leftMiddleDistal',
  mixamoriglefthandring1: 'leftRingProximal',
  mixamoriglefthandring2: 'leftRingIntermediate',
  mixamoriglefthandring3: 'leftRingDistal',
  mixamoriglefthandpinky1: 'leftLittleProximal',
  mixamoriglefthandpinky2: 'leftLittleIntermediate',
  mixamoriglefthandpinky3: 'leftLittleDistal',

  mixamorigrighthandthumb1: 'rightThumbMetacarpal',
  mixamorigrighthandthumb2: 'rightThumbProximal',
  mixamorigrighthandthumb3: 'rightThumbDistal',
  mixamorigrighthandindex1: 'rightIndexProximal',
  mixamorigrighthandindex2: 'rightIndexIntermediate',
  mixamorigrighthandindex3: 'rightIndexDistal',
  mixamorigrighthandmiddle1: 'rightMiddleProximal',
  mixamorigrighthandmiddle2: 'rightMiddleIntermediate',
  mixamorigrighthandmiddle3: 'rightMiddleDistal',
  mixamorigrighthandring1: 'rightRingProximal',
  mixamorigrighthandring2: 'rightRingIntermediate',
  mixamorigrighthandring3: 'rightRingDistal',
  mixamorigrighthandpinky1: 'rightLittleProximal',
  mixamorigrighthandpinky2: 'rightLittleIntermediate',
  mixamorigrighthandpinky3: 'rightLittleDistal'
};

export function stripBoneNamespacePrefix(rawName) {
  if (!rawName || typeof rawName !== 'string') return '';
  let s = rawName.trim();
  // Strip path/armature namespaces like "Armature|", "mixamorig:", "RootNode.", "Skeleton/"
  s = s.replace(/^.*[:|/]/, '').trim();
  s = s.replace(/^(?:rootnode|armature|skeleton|rig|character\d*)[._]+/i, '');
  s = s.replace(/^mixamorig\d*[_:]?/i, '');
  return s.trim();
}

export function resolveVRMBoneName(rawName) {
  if (!rawName || typeof rawName !== 'string') return null;
  const direct = CANONICAL_BONE_LOOKUP.get(rawName);
  if (direct) return direct;
  const cleaned = stripBoneNamespacePrefix(rawName);
  const byClean = CANONICAL_BONE_LOOKUP.get(cleaned) || CANONICAL_BONE_LOOKUP.get(cleaned.toLowerCase());
  if (byClean) return byClean;

  let key = cleaned.toLowerCase().replace(/[\s.-]+/g, '_');
  let keyNoSep = key.replace(/_/g, '');
  if (BONE_ALIAS_MAP[key] || BONE_ALIAS_MAP[keyNoSep]) {
    return BONE_ALIAS_MAP[key] || BONE_ALIAS_MAP[keyNoSep];
  }

  // Strip common rig prefixes: Bip001 / Bip01 / CC_Base_ / J_Bip_C|L|R_ / DEF- / ORG- / Bone_
  let stripped = key
    .replace(/^bip0*\d+_*/, '')
    .replace(/^cc_base_/, '')
    .replace(/^(?:def|org|mch|bone)_+/, '');
  const jBipMatch = stripped.match(/^j_bip_([clr])_(.+)$/);
  if (jBipMatch) {
    stripped = jBipMatch[1] === 'c' ? jBipMatch[2] : `${jBipMatch[1]}_${jBipMatch[2]}`;
  }
  if (stripped && stripped !== key) {
    const byStrippedCanon = CANONICAL_BONE_LOOKUP.get(stripped);
    if (byStrippedCanon) return byStrippedCanon;
    const strippedNoSep = stripped.replace(/_/g, '');
    return BONE_ALIAS_MAP[stripped] || BONE_ALIAS_MAP[strippedNoSep] || CANONICAL_BONE_LOOKUP.get(strippedNoSep) || null;
  }
  return null;
}

// Raw parsed file caches (shared across character switches for 0ms instant reuse)
const rawVrmaCache = new Map(); // url -> Promise<VRMAnimation>
const rawBvhCache = new Map();  // url -> Promise<{ skeleton, clip, boneMap, restHipsHeight }>
const rawGenericAnimCache = new Map(); // url -> Promise<{ animations }>
// Per-model retargeted clip cache: `${modelKey}::${url}` -> Promise<THREE.AnimationClip>
const retargetedClipCache = new Map();
const MAX_CLIP_CACHE_ENTRIES = 128;

function clamp(v, lo, hi) {
  return v < lo ? lo : (v > hi ? hi : v);
}

function setBoundedCache(map, key, val, maxEntries) {
  if (map.has(key)) map.delete(key);
  map.set(key, val);
  while (map.size > maxEntries) {
    const oldestKey = map.keys().next().value;
    map.delete(oldestKey);
  }
}

export function clearModelAnimationCache(modelKey) {
  if (!modelKey) return;
  const prefix = `${modelKey}::`;
  for (const k of Array.from(retargetedClipCache.keys())) {
    if (k.startsWith(prefix)) retargetedClipCache.delete(k);
  }
}

export function clearAllAnimationCaches() {
  retargetedClipCache.clear();
  rawVrmaCache.clear();
  rawBvhCache.clear();
  rawGenericAnimCache.clear();
}

export function getVrmRestHipsPosition(vrm) {
  const restPos = vrm?.humanoid?.normalizedRestPose?.hips?.position;
  if (Array.isArray(restPos) && restPos.length >= 3 && Math.abs(restPos[1]) > 0.05) {
    return new THREE.Vector3(restPos[0], restPos[1], restPos[2]);
  }
  const hipsNode = vrm?.humanoid?.getNormalizedBoneNode?.('hips');
  if (hipsNode) {
    const y = Math.abs(hipsNode.position.y - (vrm?.scene?.position?.y || 0));
    if (y > 0.05) return new THREE.Vector3(hipsNode.position.x, y, hipsNode.position.z);
  }
  return new THREE.Vector3(0, 0.85, 0);
}

export function ensureLookAtProxy(vrm) {
  if (!vrm || !vrm.lookAt || !vrm.scene) return null;
  let proxy = vrm.scene.children.find((c) => c instanceof VRMLookAtQuaternionProxy || c.name === 'VRMLookAtQuaternionProxy');
  if (!proxy) {
    proxy = new VRMLookAtQuaternionProxy(vrm.lookAt);
    proxy.name = 'VRMLookAtQuaternionProxy';
    vrm.scene.add(proxy);
  }
  return proxy;
}

/**
 * Stabilizes horizontal X/Z drift on a VRM hips.position track while keeping natural hip sway
 * and full vertical Y movement (jumps, squats, sitting, breathing).
 */
function lockHipsHorizontalDrift(track, restHipsPos, maxHorizDrift = 0.075) {
  if (!track || !track.values || track.values.length < 3) return track;
  const src = track.values;
  const dst = new Float32Array(src.length);
  const anchorX = src[0];
  const anchorZ = src[2];
  for (let i = 0; i < src.length; i += 3) {
    const dx = clamp(src[i] - anchorX, -maxHorizDrift, maxHorizDrift);
    const dz = clamp(src[i + 2] - anchorZ, -maxHorizDrift, maxHorizDrift);
    dst[i] = restHipsPos.x + dx;
    dst[i + 1] = src[i + 1];
    dst[i + 2] = restHipsPos.z + dz;
  }
  return new THREE.VectorKeyframeTrack(track.name, Float32Array.from(track.times), dst);
}

async function fetchRawVRMA(url) {
  if (rawVrmaCache.has(url)) return rawVrmaCache.get(url);
  const p = (async () => {
    const loader = new GLTFLoader();
    loader.crossOrigin = 'anonymous';
    // Compatibility shim: early VRMC_vrm_animation files omit `specVersion: "1.0"`,
    // which VRMAnimationLoaderPlugin v3.2.0 strictly checks in `afterRoot`.
    loader.register((parser) => {
      const plugin = new VRMAnimationLoaderPlugin(parser);
      const origAfterRoot = plugin.afterRoot.bind(plugin);
      plugin.afterRoot = async function patchedAfterRoot(gltf) {
        const json = gltf?.parser?.json || parser?.json;
        const ext = json?.extensions?.VRMC_vrm_animation;
        if (ext) {
          if (!ext.specVersion) ext.specVersion = '1.0';
          if (!Array.isArray(json.extensionsUsed)) {
            json.extensionsUsed = ['VRMC_vrm_animation'];
          } else if (!json.extensionsUsed.includes('VRMC_vrm_animation')) {
            json.extensionsUsed.push('VRMC_vrm_animation');
          }
        }
        return origAfterRoot(gltf);
      };
      return plugin;
    });
    const gltf = await loader.loadAsync(url);
    const vrmAnim = gltf?.userData?.vrmAnimations?.[0];
    if (!vrmAnim) {
      throw new Error(`No VRMAnimation found in ${url}`);
    }
    return vrmAnim;
  })().catch((err) => {
    rawVrmaCache.delete(url);
    throw err;
  });
  rawVrmaCache.set(url, p);
  return p;
}

/**
 * Load & retarget a native .vrma file onto a VRM 0.x or VRM 1.0 model.
 */
export async function loadVRMAClip(url, vrm, options = {}) {
  if (!vrm || !vrm.humanoid) throw new Error('loadVRMAClip requires a valid VRM instance');
  const maxHorizDrift = typeof options.maxHorizDrift === 'number' ? options.maxHorizDrift : 0.075;
  ensureLookAtProxy(vrm);

  const vrmAnim = await fetchRawVRMA(url);
  const rawClip = createVRMAnimationClip(vrmAnim, vrm);
  const hipsNodeName = vrm.humanoid.getNormalizedBoneNode('hips')?.name;
  const hipsPosTrackName = hipsNodeName ? `${hipsNodeName}.position` : '';
  const restHipsPos = getVrmRestHipsPosition(vrm);

  const filteredTracks = [];
  for (const track of rawClip.tracks) {
    // Keep live 60fps mouse gaze tracking free from static VRMLookAtQuaternionProxy overrides
    if (track.name.startsWith('VRMLookAtQuaternionProxy.')) continue;
    if (hipsPosTrackName && track.name === hipsPosTrackName) {
      filteredTracks.push(lockHipsHorizontalDrift(track, restHipsPos, maxHorizDrift));
    } else {
      filteredTracks.push(track);
    }
  }

  const clip = new THREE.AnimationClip(options.clipName || url, rawClip.duration, filteredTracks);
  return clip;
}

/**
 * Detects and skips Blender BVH exporter bind-pose frame-0 spikes
 * (e.g., where frame 0 writes absolute hips.y into Yposition and BVHLoader adds offset.y again,
 * doubling hips height to ~24 units before settling on frame 1..3).
 */
function detectBvhLeadInStartFrame(hipsPosTrack, restHipsHeight) {
  if (!hipsPosTrack || !hipsPosTrack.values || hipsPosTrack.times.length <= 6) return 0;
  const vals = hipsPosTrack.values;
  const totalFrames = hipsPosTrack.times.length;
  const y0 = vals[1];
  if (y0 <= restHipsHeight * 1.42) return 0;

  const maxScan = Math.min(8, totalFrames - 2);
  for (let k = 1; k <= maxScan; k++) {
    const yk = vals[k * 3 + 1];
    const yNext = vals[(k + 1) * 3 + 1];
    if (yk <= restHipsHeight * 1.35 && Math.abs(yNext - yk) <= restHipsHeight * 0.16) {
      return k;
    }
  }
  return 1;
}

async function fetchRawBVH(url) {
  if (rawBvhCache.has(url)) return rawBvhCache.get(url);
  const p = (async () => {
    const loader = new BVHLoader();
    loader.animateBonePositions = true;
    loader.animateBoneRotations = true;
    const result = await loader.loadAsync(url);
    const rootBone = result?.skeleton?.bones?.[0];
    if (!rootBone || !result.clip) {
      throw new Error(`Invalid BVH skeleton/clip in ${url}`);
    }
    rootBone.updateMatrixWorld(true);

    const boneMap = new Map();
    const _worldPos = new THREE.Vector3();
    let minRestY = Infinity;
    let hipsWorldY = 0;

    for (const b of result.skeleton.bones) {
      if (b.name && b.name !== 'ENDSITE') {
        boneMap.set(b.name, b);
      }
      b.getWorldPosition(_worldPos);
      if (_worldPos.y < minRestY) minRestY = _worldPos.y;
      if (resolveVRMBoneName(b.name) === 'hips') {
        hipsWorldY = _worldPos.y;
      }
    }

    const hipsBone = result.skeleton.getBoneByName('hips') || rootBone;
    const rawHipsY = Math.abs(hipsWorldY || hipsBone.position.y);
    const floorAdjusted = (Number.isFinite(minRestY) && minRestY < hipsWorldY - 1.0)
      ? Math.abs(hipsWorldY - Math.max(0, minRestY))
      : rawHipsY;
    const restHipsHeight = Math.max(0.01, floorAdjusted || rawHipsY || 10.68);

    return {
      skeleton: result.skeleton,
      clip: result.clip,
      boneMap,
      restHipsHeight
    };
  })().catch((err) => {
    rawBvhCache.delete(url);
    throw err;
  });
  rawBvhCache.set(url, p);
  return p;
}

/**
 * Load & retarget a .bvh motion-capture file onto a VRM 0.x or VRM 1.0 model.
 * Strictly non-destructive to cached BVH tracks so VRM 0.x and VRM 1.0 models can share raw cache.
 */
export async function loadBVHClip(url, vrm, options = {}) {
  if (!vrm || !vrm.humanoid) throw new Error('loadBVHClip requires a valid VRM instance');
  const maxHorizDrift = typeof options.maxHorizDrift === 'number' ? options.maxHorizDrift : 0.065;
  const isVrm0 = String(vrm?.meta?.metaVersion) === '0';

  const bvhData = await fetchRawBVH(url);
  const { clip: rawClip, boneMap, restHipsHeight: motionHipsHeight } = bvhData;

  const restHipsPos = getVrmRestHipsPosition(vrm);
  const vrmHipsHeight = Math.max(0.15, restHipsPos.y);
  const hipsPositionScale = vrmHipsHeight / motionHipsHeight;

  // Detect bind-pose spike lead-in frame(s) from the hips.position track
  const rawHipsPosTrack = rawClip.tracks.find((t) => {
    const dot = t.name.lastIndexOf('.');
    if (dot < 0 || t.name.slice(dot + 1) !== 'position') return false;
    return resolveVRMBoneName(t.name.slice(0, dot)) === 'hips';
  });
  const startFrame = detectBvhLeadInStartFrame(rawHipsPosTrack, motionHipsHeight);
  const timeOffset = (rawHipsPosTrack && startFrame > 0) ? rawHipsPosTrack.times[startFrame] : 0;

  const tracks = [];
  const restRotationInverse = new THREE.Quaternion();
  const parentRestWorldRotation = new THREE.Quaternion();
  const _quat = new THREE.Quaternion();

  for (const track of rawClip.tracks) {
    const dotIdx = track.name.lastIndexOf('.');
    if (dotIdx < 0) continue;
    const rawBoneName = track.name.slice(0, dotIdx);
    const propertyName = track.name.slice(dotIdx + 1);
    const vrmBoneName = resolveVRMBoneName(rawBoneName);
    if (!vrmBoneName) continue;

    // Only animate position on 'hips' — never overwrite VRM child bone lengths!
    if (propertyName === 'position' && vrmBoneName !== 'hips') continue;
    if (propertyName !== 'quaternion' && propertyName !== 'position') continue;

    const vrmNode = vrm.humanoid.getNormalizedBoneNode(vrmBoneName);
    const bvhBone = boneMap.get(rawBoneName);
    if (!vrmNode || !vrmNode.name || !bvhBone) continue;

    const totalFrames = track.times.length;
    const sliceStart = Math.min(startFrame, Math.max(0, totalFrames - 1));
    const outFrameCount = totalFrames - sliceStart;
    if (outFrameCount <= 0) continue;

    const outTimes = new Float32Array(outFrameCount);
    const t0 = startFrame > 0 ? track.times[sliceStart] : timeOffset;
    for (let f = 0; f < outFrameCount; f++) {
      outTimes[f] = Math.max(0, track.times[sliceStart + f] - t0);
    }

    if (propertyName === 'quaternion') {
      bvhBone.getWorldQuaternion(restRotationInverse).invert();
      if (bvhBone.parent) {
        bvhBone.parent.getWorldQuaternion(parentRestWorldRotation);
      } else {
        parentRestWorldRotation.identity();
      }

      const outValues = new Float32Array(outFrameCount * 4);
      for (let f = 0; f < outFrameCount; f++) {
        const srcBase = (sliceStart + f) * 4;
        const dstBase = f * 4;
        _quat.set(
          track.values[srcBase],
          track.values[srcBase + 1],
          track.values[srcBase + 2],
          track.values[srcBase + 3]
        );
        _quat.premultiply(parentRestWorldRotation).multiply(restRotationInverse);

        outValues[dstBase] = isVrm0 ? -_quat.x : _quat.x;
        outValues[dstBase + 1] = _quat.y;
        outValues[dstBase + 2] = isVrm0 ? -_quat.z : _quat.z;
        outValues[dstBase + 3] = _quat.w;
      }

      tracks.push(new THREE.QuaternionKeyframeTrack(`${vrmNode.name}.quaternion`, outTimes, outValues));
    } else if (propertyName === 'position' && vrmBoneName === 'hips') {
      const outValues = new Float32Array(outFrameCount * 3);
      const anchorBase = sliceStart * 3;
      const anchorX = track.values[anchorBase];
      const anchorZ = track.values[anchorBase + 2];

      for (let f = 0; f < outFrameCount; f++) {
        const srcBase = (sliceStart + f) * 3;
        const dstBase = f * 3;
        const rawDx = (track.values[srcBase] - anchorX) * hipsPositionScale;
        const rawY = track.values[srcBase + 1] * hipsPositionScale;
        const rawDz = (track.values[srcBase + 2] - anchorZ) * hipsPositionScale;

        const clampedDx = clamp(rawDx, -maxHorizDrift, maxHorizDrift);
        const clampedDz = clamp(rawDz, -maxHorizDrift, maxHorizDrift);

        outValues[dstBase] = restHipsPos.x + (isVrm0 ? -clampedDx : clampedDx);
        outValues[dstBase + 1] = Math.max(0.03, rawY);
        outValues[dstBase + 2] = restHipsPos.z + (isVrm0 ? -clampedDz : clampedDz);
      }

      tracks.push(new THREE.VectorKeyframeTrack(`${vrmNode.name}.position`, outTimes, outValues));
    }
  }

  const duration = tracks.reduce((mx, tr) => {
    const last = tr.times.length > 0 ? tr.times[tr.times.length - 1] : 0;
    return Math.max(mx, last);
  }, 0);

  return new THREE.AnimationClip(options.clipName || url, duration, tracks);
}

/**
 * Unified cached loader for VRM animations (.vrma or .bvh) keyed by (modelKey, url).
 */
export async function loadRetargetedClip({ url, vrm, modelKey = 'default', maxHorizDrift } = {}) {
  if (!url || !vrm) return null;
  const cleanUrl = url.split('?')[0].toLowerCase();
  const cacheKey = `${modelKey}::${url}`;
  if (retargetedClipCache.has(cacheKey)) {
    return retargetedClipCache.get(cacheKey);
  }

  const promise = (async () => {
    if (cleanUrl.endsWith('.vrma')) {
      return await loadVRMAClip(url, vrm, { clipName: url, maxHorizDrift });
    }
    if (cleanUrl.endsWith('.bvh')) {
      return await loadBVHClip(url, vrm, { clipName: url, maxHorizDrift });
    }
    throw new Error(`Unsupported 3D animation format: ${url}`);
  })().catch((err) => {
    retargetedClipCache.delete(cacheKey);
    throw err;
  });

  setBoundedCache(retargetedClipCache, cacheKey, promise, MAX_CLIP_CACHE_ENTRIES);
  return promise;
}

// ============================================================================
// GENERIC .GLB SUPPORT (Tripo3D / Hunyuan3D / Sketchfab / Mixamo fallback)
// ============================================================================

const EMBEDDED_STATE_KEYWORDS = {
  idle: ['idle', 'stand', 'breath', 'wait', 'relax', 'rest', 'default', 'pose'],
  walk: ['walk', 'run', 'jog', 'move', 'locomotion', 'patrol', 'step'],
  patrol: ['walk', 'run', 'jog', 'move', 'locomotion', 'patrol', 'step'],
  working: ['work', 'type', 'typing', 'sit', 'focus', 'game', 'action', 'attack', 'cast'],
  thinking: ['think', 'look', 'curious', 'ponder', 'idle'],
  speaking: ['speak', 'talk', 'chat', 'greet', 'wave', 'idle'],
  happy: ['happy', 'joy', 'dance', 'jump', 'cheer', 'clap', 'victory', 'win', 'celebrate'],
  jealous: ['jealous', 'angry', 'annoy', 'mad', 'stomp', 'shake', 'no', 'hit'],
  error: ['error', 'sad', 'cry', 'hurt', 'damage', 'defeat', 'fall', 'lose'],
  approval: ['approval', 'surprise', 'wave', 'hello', 'greet', 'alert', 'jump'],
  sleeping: ['sleep', 'lay', 'lie', 'rest', 'sit', 'tired'],
  pet: ['pet', 'happy', 'shy', 'nod', 'wave', 'greet', 'joy'],
  poke: ['poke', 'surprise', 'hit', 'react', 'jump', 'damage'],
  dragged: ['drag', 'fall', 'float', 'fly', 'jump', 'air']
};

/**
 * Picks the best matching embedded AnimationClip from a generic GLB's `gltf.animations`.
 */
export function pickEmbeddedGlbClip(animations, stateKey = 'idle') {
  if (!Array.isArray(animations) || animations.length === 0) return null;
  const rawKey = String(stateKey || 'idle').trim().toLowerCase();
  const baseKey = rawKey.split('/').pop().replace(/\.(glb|gltf|fbx|bvh|vrma)(\?.*)?$/i, '');
  const exact = animations.find((clip) => (clip?.name || '').trim().toLowerCase() === baseKey);
  if (exact) return exact;
  const hints = EMBEDDED_STATE_KEYWORDS[baseKey] || EMBEDDED_STATE_KEYWORDS[rawKey] || EMBEDDED_STATE_KEYWORDS.idle;
  for (const kw of hints) {
    const match = animations.find((clip) => (clip?.name || '').toLowerCase().includes(kw));
    if (match) return match;
  }
  return animations[0] || null;
}

/**
 * Discovers common humanoid bones inside an arbitrary rigged .glb / .fbx scene
 * (Hunyuan AutoRigging / Bip001 / Mixamo / Tripo / Blender / UE / CC)
 * and records their rest pose so external FBX/GLB clips, BVH/VRMA retargeting,
 * 60fps procedural breathing, head gaze, and bone-mounted 3D props work cleanly.
 */
export function discoverGenericHumanoidBones(rootScene) {
  const bones = {};
  const restQuats = {};
  const restWorldQuats = {};
  const restPositions = {};
  if (!rootScene) return { bones, restQuats, restWorldQuats, restPositions, hasRig: false };

  rootScene.updateMatrixWorld(true);

  const patterns = [
    ['head', /^(mixamorig:?head|head(_?\d+)?|bip0*\d*[\s_]*head|def[_-]head)$/i, /\bhead\b/i],
    ['neck', /^(mixamorig:?neck|neck(_?\d+)?|bip0*\d*[\s_]*neck|def[_-]neck)$/i, /\bneck\b/i],
    ['upperChest', /^(mixamorig:?spine2|upper_?chest|spine_?03|spine2|bip0*\d*[\s_]*spine2)$/i, /upper.?chest|spine.?2|spine.?03/i],
    ['chest', /^(mixamorig:?spine1|chest|spine_?02|spine1|bip0*\d*[\s_]*spine1)$/i, /\bchest\b|spine.?1|spine.?02/i],
    ['spine', /^(mixamorig:?spine|spine(_?01)?|bip0*\d*[\s_]*spine)$/i, /(?:^|[_:\s])spine(?:_?01)?$/i],
    ['hips', /^(mixamorig:?hips|hips?|pelvis|waist|bip0*\d*[\s_]*pelvis)$/i, /hips?|pelvis/i],
    ['leftShoulder', /^(mixamorig:?leftshoulder|clavicle[._]l|l[._]clavicle|shoulder[._]l|l[._]shoulder|bip0*\d*[\s_]*l[\s_]*clavicle)$/i, /(?:left|\bl[._\s]).*(?:clavicle|shoulder)|(?:clavicle|shoulder).*[._]l$/i],
    ['rightShoulder', /^(mixamorig:?rightshoulder|clavicle[._]r|r[._]clavicle|shoulder[._]r|r[._]shoulder|bip0*\d*[\s_]*r[\s_]*clavicle)$/i, /(?:right|\br[._\s]).*(?:clavicle|shoulder)|(?:clavicle|shoulder).*[._]r$/i],
    ['leftUpperArm', /^(mixamorig:?leftarm|upper_?arm[._]l|l[._]upper_?arm|left_?upper_?arm|left_?arm|l[._]arm|bip0*\d*[\s_]*l[\s_]*upperarm)$/i, /(?:left|\bl[._\s]).*(?:upper.?arm|\barm\b)|upper.?arm.*[._]l$/i],
    ['rightUpperArm', /^(mixamorig:?rightarm|upper_?arm[._]r|r[._]upper_?arm|right_?upper_?arm|right_?arm|r[._]arm|bip0*\d*[\s_]*r[\s_]*upperarm)$/i, /(?:right|\br[._\s]).*(?:upper.?arm|\barm\b)|upper.?arm.*[._]r$/i],
    ['leftLowerArm', /^(mixamorig:?leftforearm|forearm[._]l|lower_?arm[._]l|l[._]forearm|l[._]lower_?arm|left_?forearm|left_?lower_?arm|bip0*\d*[\s_]*l[\s_]*forearm)$/i, /(?:left|\bl[._\s]).*(?:forearm|lower.?arm)|(?:forearm|lower.?arm).*[._]l$/i],
    ['rightLowerArm', /^(mixamorig:?rightforearm|forearm[._]r|lower_?arm[._]r|r[._]forearm|r[._]lower_?arm|right_?forearm|right_?lower_?arm|bip0*\d*[\s_]*r[\s_]*forearm)$/i, /(?:right|\br[._\s]).*(?:forearm|lower.?arm)|(?:forearm|lower.?arm).*[._]r$/i],
    ['leftHand', /^(mixamorig:?lefthand|hand[._]l|l[._]hand|left_?hand|bip0*\d*[\s_]*l[\s_]*hand)$/i, /(?:left|\bl[._\s]).*(?:hand|wrist)|hand[._]l$/i],
    ['rightHand', /^(mixamorig:?righthand|hand[._]r|r[._]hand|right_?hand|bip0*\d*[\s_]*r[\s_]*hand)$/i, /(?:right|\br[._\s]).*(?:hand|wrist)|hand[._]r$/i],
    ['leftUpperLeg', /^(mixamorig:?leftupleg|thigh[._]l|l[._]thigh|upleg[._]l|l[._]upleg|left_?thigh|left_?up_?leg|bip0*\d*[\s_]*l[\s_]*thigh)$/i, /(?:left|\bl[._\s]).*(?:thigh|up.?leg)|thigh[._]l$/i],
    ['rightUpperLeg', /^(mixamorig:?rightupleg|thigh[._]r|r[._]thigh|upleg[._]r|r[._]upleg|right_?thigh|right_?up_?leg|bip0*\d*[\s_]*r[\s_]*thigh)$/i, /(?:right|\br[._\s]).*(?:thigh|up.?leg)|thigh[._]r$/i],
    ['leftLowerLeg', /^(mixamorig:?leftleg|calf[._]l|shin[._]l|l[._]calf|l[._]shin|left_?calf|left_?leg|bip0*\d*[\s_]*l[\s_]*calf)$/i, /(?:left|\bl[._\s]).*(?:calf|shin|lower.?leg)|(?:calf|shin)[._]l$/i],
    ['rightLowerLeg', /^(mixamorig:?rightleg|calf[._]r|shin[._]r|r[._]calf|r[._]shin|right_?calf|right_?leg|bip0*\d*[\s_]*r[\s_]*calf)$/i, /(?:right|\br[._\s]).*(?:calf|shin|lower.?leg)|(?:calf|shin)[._]r$/i],
    ['leftFoot', /^(mixamorig:?leftfoot|foot[._]l|l[._]foot|left_?foot|bip0*\d*[\s_]*l[\s_]*foot)$/i, /(?:left|\bl[._\s]).*foot|foot[._]l$/i],
    ['rightFoot', /^(mixamorig:?rightfoot|foot[._]r|r[._]foot|right_?foot|bip0*\d*[\s_]*r[\s_]*foot)$/i, /(?:right|\br[._\s]).*foot|foot[._]r$/i]
  ];

  const boneNodes = [];
  const otherNodes = [];
  rootScene.traverse((obj) => {
    if (!obj || !obj.name) return;
    if (obj.isMesh || obj.isSkinnedMesh || obj.isLight || obj.isCamera) return;
    if (obj.isBone || obj.type === 'Bone') {
      boneNodes.push(obj);
    } else if (obj.type === 'Object3D' || obj.type === 'Group') {
      otherNodes.push(obj);
    }
  });
  const allNodes = boneNodes.length > 0 ? [...boneNodes, ...otherNodes] : otherNodes;

  // First try canonical/alias resolver (prioritizing real Bone instances over Object3D groups)
  for (const obj of allNodes) {
    const mapped = resolveVRMBoneName(obj.name) || resolveVRMBoneName(obj.userData?.originalName);
    if (mapped && !bones[mapped]) {
      bones[mapped] = obj;
    }
  }

  // Fallback regex matching for non-standard rigs
  const primaryPool = boneNodes.length > 0 ? boneNodes : allNodes;
  for (const [slot, strictRe, looseRe] of patterns) {
    if (bones[slot]) continue;
    const strictHit = allNodes.find((n) => {
      const bare = stripBoneNamespacePrefix(n.userData?.originalName || n.name);
      return strictRe.test(bare);
    });
    if (strictHit) {
      bones[slot] = strictHit;
      continue;
    }
    const looseHit = primaryPool.find((n) => {
      const nm = n.userData?.originalName || n.name;
      return looseRe.test(nm) && !/end|nub|ik|target|pole|eye|hair|twist|thumb|index|middle|ring|pinky|skirt|ribbon/i.test(nm);
    });
    if (looseHit) bones[slot] = looseHit;
  }

  const _wq = new THREE.Quaternion();
  for (const [slot, node] of Object.entries(bones)) {
    restQuats[slot] = node.quaternion.clone();
    node.getWorldQuaternion(_wq);
    restWorldQuats[slot] = _wq.clone();
    restPositions[slot] = node.position.clone();
  }

  const hasRig = Boolean(bones.head || bones.neck || bones.chest || bones.spine || bones.hips);
  return { bones, restQuats, restWorldQuats, restPositions, hasRig };
}

// ============================================================================
// HUNYUAN 3D EXTERNAL .FBX / .GLB / .BVH / .VRMA MULTI-CLIP LOADER FOR GENERIC RIGS
// ============================================================================

function normalizeBareBoneLookupKey(rawName) {
  if (!rawName || typeof rawName !== 'string') return '';
  return stripBoneNamespacePrefix(rawName)
    .toLowerCase()
    .replace(/^bip0*\d+[\s_.-]*/, '')
    .replace(/[\s_.-]+/g, '');
}

async function fetchRawGenericAnimFile(url) {
  if (rawGenericAnimCache.has(url)) return rawGenericAnimCache.get(url);
  const cleanUrl = url.split('?')[0].toLowerCase();
  const p = (async () => {
    if (cleanUrl.endsWith('.fbx')) {
      const loader = new FBXLoader();
      loader.crossOrigin = 'anonymous';
      const fbxGroup = await loader.loadAsync(url);
      return {
        animations: Array.isArray(fbxGroup?.animations) ? fbxGroup.animations : []
      };
    }
    const loader = new GLTFLoader();
    loader.crossOrigin = 'anonymous';
    const gltf = await loader.loadAsync(url);
    return {
      animations: Array.isArray(gltf?.animations) ? gltf.animations : []
    };
  })().catch((err) => {
    rawGenericAnimCache.delete(url);
    throw err;
  });
  setBoundedCache(rawGenericAnimCache, url, p, 48);
  return p;
}

function splitTrackNodeAndProperty(trackName) {
  if (!trackName || typeof trackName !== 'string') return null;
  // Handle morphTargetInfluences[...] or standard .quaternion / .position / .scale
  const dotIdx = trackName.lastIndexOf('.');
  if (dotIdx <= 0) return null;
  return {
    nodePart: trackName.slice(0, dotIdx),
    propPart: trackName.slice(dotIdx + 1)
  };
}

function detectLocalUpAxisIndex(targetNode, targetRoot) {
  if (!targetNode || !targetNode.parent) return 1;
  const rootQuat = new THREE.Quaternion();
  const parentQuat = new THREE.Quaternion();
  if (targetRoot) targetRoot.getWorldQuaternion(rootQuat);
  targetNode.parent.getWorldQuaternion(parentQuat);
  // World up in targetRoot's upright frame is (0, 1, 0) rotated by rootQuat
  const upVec = new THREE.Vector3(0, 1, 0).applyQuaternion(rootQuat);
  upVec.applyQuaternion(parentQuat.invert());
  const ax = Math.abs(upVec.x);
  const ay = Math.abs(upVec.y);
  const az = Math.abs(upVec.z);
  if (ay >= ax && ay >= az) return 1;
  if (az >= ax && az >= ay) return 2;
  return 0;
}

/**
 * Strips horizontal X/Z root motion drift on Hips / Root Pelvis `.position` tracks while
 * strictly preserving frame-0 X/Z anchor and original vertical Y rhythm in the FBX/GLB's
 * native bone coordinate units (never mixing cm 100.0 with m 1.0!).
 */
function stripGenericRootHorizontalDrift(track, targetNode, targetRoot, unitScale = 1.0) {
  if (!track || !track.values || track.values.length < 3) return track;
  const src = track.values;
  const dst = new Float32Array(src.length);
  const upAxis = detectLocalUpAxisIndex(targetNode, targetRoot);

  const x0 = src[0] * unitScale;
  const y0 = src[1] * unitScale;
  const z0 = src[2] * unitScale;

  for (let i = 0; i < src.length; i += 3) {
    if (upAxis === 1) {
      // Standard Y-up bone parent: lock X/Z to frame 0, preserve exact vertical Y bounce!
      dst[i] = x0;
      dst[i + 1] = src[i + 1] * unitScale;
      dst[i + 2] = z0;
    } else if (upAxis === 2) {
      // Z-up rotated Armature parent (-90 deg X): local X/Y are horizontal, local Z is vertical!
      dst[i] = x0;
      dst[i + 1] = y0;
      dst[i + 2] = src[i + 2] * unitScale;
    } else {
      // X-up rotated parent (e.g. Bip001 sideways parent): local Y/Z horizontal, local X vertical
      dst[i] = src[i] * unitScale;
      dst[i + 1] = y0;
      dst[i + 2] = z0;
    }
  }
  return new THREE.VectorKeyframeTrack(track.name, Float32Array.from(track.times), dst);
}

/**
 * Retargets a motion-capture .bvh clip onto an arbitrary generic .fbx / .glb humanoid skeleton
 * using rest-world quaternion conjugation + A-pose/T-pose arm direction alignment.
 */
async function retargetBVHToGenericRig(url, targetRoot, humanoidBones) {
  if (!humanoidBones?.hasRig || !targetRoot) return null;
  const bvhData = await fetchRawBVH(url);
  const { clip: rawClip, boneMap, restHipsHeight: motionHipsHeight } = bvhData;

  targetRoot.updateMatrixWorld(true);
  const rootWorldQuat = new THREE.Quaternion();
  targetRoot.getWorldQuaternion(rootWorldQuat);
  const rootWorldQuatInv = rootWorldQuat.clone().invert();

  // Record target bone rest quaternions in targetRoot-local world orientation
  const targetBones = humanoidBones.bones || {};
  const restLocalQ = {};
  const restCharWorldQ = {};
  const _wq = new THREE.Quaternion();
  for (const [slot, node] of Object.entries(targetBones)) {
    if (!node) continue;
    restLocalQ[slot] = (humanoidBones.restQuats?.[slot] || node.quaternion).clone();
    if (humanoidBones.restWorldQuats?.[slot]) {
      restCharWorldQ[slot] = humanoidBones.restWorldQuats[slot].clone();
    } else {
      node.getWorldQuaternion(_wq);
      restCharWorldQ[slot] = _wq.clone().premultiply(rootWorldQuatInv);
    }
  }

  // Compute A-pose <-> T-pose limb alignment quaternions for upper/lower arms so arms never clip into skirt/hips
  const armAlignQ = {};
  const limbChildPairs = [
    ['leftUpperArm', 'leftLowerArm'],
    ['leftLowerArm', 'leftHand'],
    ['rightUpperArm', 'rightLowerArm'],
    ['rightLowerArm', 'rightHand']
  ];
  const _pA = new THREE.Vector3();
  const _pB = new THREE.Vector3();
  for (const [parentSlot, childSlot] of limbChildPairs) {
    const tParent = targetBones[parentSlot];
    const tChild = targetBones[childSlot];
    if (!tParent || !tChild) continue;
    let bvhParent = null;
    let bvhChild = null;
    for (const [bName, bNode] of boneMap.entries()) {
      const mapped = resolveVRMBoneName(bName);
      if (mapped === parentSlot && !bvhParent) bvhParent = bNode;
      if (mapped === childSlot && !bvhChild) bvhChild = bNode;
    }
    if (!bvhParent || !bvhChild) continue;
    tParent.getWorldPosition(_pA);
    tChild.getWorldPosition(_pB);
    const tDir = _pB.clone().sub(_pA).applyQuaternion(rootWorldQuatInv).normalize();
    bvhParent.getWorldPosition(_pA);
    bvhChild.getWorldPosition(_pB);
    const bDir = _pB.clone().sub(_pA).normalize();
    if (tDir.lengthSq() > 0.5 && bDir.lengthSq() > 0.5) {
      armAlignQ[parentSlot] = new THREE.Quaternion().setFromUnitVectors(tDir, bDir);
    }
  }

  const rawHipsPosTrack = rawClip.tracks.find((t) => {
    const sp = splitTrackNodeAndProperty(t.name);
    return sp && sp.propPart === 'position' && resolveVRMBoneName(sp.nodePart) === 'hips';
  });
  const startFrame = detectBvhLeadInStartFrame(rawHipsPosTrack, motionHipsHeight);
  const timeOffset = (rawHipsPosTrack && startFrame > 0) ? rawHipsPosTrack.times[startFrame] : 0;

  // First compute per-slot world delta quaternions across frames
  const slotWorldDeltas = new Map(); // slot -> { times, deltas: Float32Array }
  const bvhRestInv = new THREE.Quaternion();
  const bvhParentRest = new THREE.Quaternion();
  const _q = new THREE.Quaternion();

  for (const track of rawClip.tracks) {
    const sp = splitTrackNodeAndProperty(track.name);
    if (!sp || sp.propPart !== 'quaternion') continue;
    const slot = resolveVRMBoneName(sp.nodePart);
    if (!slot || !targetBones[slot]) continue;
    const bvhBone = boneMap.get(sp.nodePart);
    if (!bvhBone) continue;

    const totalFrames = track.times.length;
    const sliceStart = Math.min(startFrame, Math.max(0, totalFrames - 1));
    const outCount = totalFrames - sliceStart;
    if (outCount <= 0) continue;

    const outTimes = new Float32Array(outCount);
    const t0 = startFrame > 0 ? track.times[sliceStart] : timeOffset;
    for (let f = 0; f < outCount; f++) {
      outTimes[f] = Math.max(0, track.times[sliceStart + f] - t0);
    }

    bvhBone.getWorldQuaternion(bvhRestInv).invert();
    if (bvhBone.parent) bvhBone.parent.getWorldQuaternion(bvhParentRest);
    else bvhParentRest.identity();
    const align = armAlignQ[slot] || null;

    const deltas = new Float32Array(outCount * 4);
    for (let f = 0; f < outCount; f++) {
      const sb = (sliceStart + f) * 4;
      _q.set(track.values[sb], track.values[sb + 1], track.values[sb + 2], track.values[sb + 3]);
      _q.premultiply(bvhParentRest).multiply(bvhRestInv);
      if (align) _q.multiply(align);
      const db = f * 4;
      deltas[db] = _q.x;
      deltas[db + 1] = _q.y;
      deltas[db + 2] = _q.z;
      deltas[db + 3] = _q.w;
    }
    slotWorldDeltas.set(slot, { times: outTimes, deltas });
  }

  // Map node -> slot so we can find each target bone's nearest animated ancestor
  const nodeToSlot = new Map();
  for (const [slot, node] of Object.entries(targetBones)) {
    if (node) nodeToSlot.set(node, slot);
  }

  const outTracks = [];
  const _dChild = new THREE.Quaternion();
  const _dAncInv = new THREE.Quaternion();
  const _qParentWorld0 = new THREE.Quaternion();
  const _qParentWorld0Inv = new THREE.Quaternion();

  for (const [slot, { times, deltas }] of slotWorldDeltas.entries()) {
    const node = targetBones[slot];
    if (!node || !node.name) continue;

    // Find nearest ancestor that also has a world delta track
    let ancSlot = null;
    let p = node.parent;
    while (p && p !== targetRoot) {
      const s = nodeToSlot.get(p);
      if (s && slotWorldDeltas.has(s)) {
        ancSlot = s;
        break;
      }
      p = p.parent;
    }
    const ancEntry = ancSlot ? slotWorldDeltas.get(ancSlot) : null;

    if (node.parent) {
      node.parent.getWorldQuaternion(_qParentWorld0);
      _qParentWorld0.premultiply(rootWorldQuatInv);
    } else {
      _qParentWorld0.identity();
    }
    _qParentWorld0Inv.copy(_qParentWorld0).invert();
    const qLocal0 = restLocalQ[slot];

    const frameCount = times.length;
    const outVals = new Float32Array(frameCount * 4);
    for (let f = 0; f < frameCount; f++) {
      const b = f * 4;
      _dChild.set(deltas[b], deltas[b + 1], deltas[b + 2], deltas[b + 3]);
      if (ancEntry && f < ancEntry.times.length) {
        const ab = f * 4;
        _dAncInv.set(ancEntry.deltas[ab], ancEntry.deltas[ab + 1], ancEntry.deltas[ab + 2], ancEntry.deltas[ab + 3]).invert();
      } else {
        _dAncInv.identity();
      }
      // qLocal(f) = inv(Qp0) * inv(dW_anc) * dW_child * Qp0 * qLocal0
      _q.copy(_qParentWorld0Inv)
        .multiply(_dAncInv)
        .multiply(_dChild)
        .multiply(_qParentWorld0)
        .multiply(qLocal0);
      outVals[b] = _q.x;
      outVals[b + 1] = _q.y;
      outVals[b + 2] = _q.z;
      outVals[b + 3] = _q.w;
    }
    outTracks.push(new THREE.QuaternionKeyframeTrack(`${node.name}.quaternion`, times, outVals));
  }

  // Subtle vertical hips bounce in the generic skeleton's native local bone scale
  const hipsNode = targetBones.hips;
  if (rawHipsPosTrack && hipsNode && hipsNode.name) {
    const restPos = humanoidBones.restPositions?.hips || hipsNode.position;
    const upAxis = detectLocalUpAxisIndex(hipsNode, targetRoot);
    const nativeHipsHeight = Math.max(0.05, Math.abs(restPos.getComponent(upAxis)) || restPos.length() || 0.85);
    const scaleRatio = nativeHipsHeight / Math.max(0.05, motionHipsHeight);

    const totalFrames = rawHipsPosTrack.times.length;
    const sliceStart = Math.min(startFrame, Math.max(0, totalFrames - 1));
    const outCount = totalFrames - sliceStart;
    if (outCount > 0) {
      const outTimes = new Float32Array(outCount);
      const outPos = new Float32Array(outCount * 3);
      const t0 = startFrame > 0 ? rawHipsPosTrack.times[sliceStart] : timeOffset;
      const baseY0 = rawHipsPosTrack.values[sliceStart * 3 + 1];

      for (let f = 0; f < outCount; f++) {
        outTimes[f] = Math.max(0, rawHipsPosTrack.times[sliceStart + f] - t0);
        const srcY = rawHipsPosTrack.values[(sliceStart + f) * 3 + 1];
        const dy = clamp((srcY - baseY0) * scaleRatio, -nativeHipsHeight * 0.35, nativeHipsHeight * 0.45);
        outPos[f * 3] = restPos.x;
        outPos[f * 3 + 1] = restPos.y;
        outPos[f * 3 + 2] = restPos.z;
        outPos[f * 3 + upAxis] = restPos.getComponent(upAxis) + dy;
      }
      outTracks.push(new THREE.VectorKeyframeTrack(`${hipsNode.name}.position`, outTimes, outPos));
    }
  }

  if (outTracks.length === 0) return null;
  const duration = outTracks.reduce((mx, tr) => Math.max(mx, tr.times.length ? tr.times[tr.times.length - 1] : 0), 0);
  return new THREE.AnimationClip(url, duration, outTracks);
}

/**
 * Retargets a .vrma clip onto an arbitrary generic .fbx / .glb humanoid skeleton.
 */
async function retargetVRMAToGenericRig(url, targetRoot, humanoidBones) {
  if (!humanoidBones?.hasRig || !targetRoot) return null;
  const vrmAnim = await fetchRawVRMA(url);
  const rotMap = vrmAnim?.humanoidTracks?.rotation;
  if (!rotMap || typeof rotMap.entries !== 'function') return null;

  targetRoot.updateMatrixWorld(true);
  const rootWorldQuat = new THREE.Quaternion();
  targetRoot.getWorldQuaternion(rootWorldQuat);
  const rootWorldQuatInv = rootWorldQuat.clone().invert();

  const targetBones = humanoidBones.bones || {};
  const nodeToSlot = new Map();
  for (const [slot, node] of Object.entries(targetBones)) {
    if (node) nodeToSlot.set(node, slot);
  }

  // Compute A-pose -> T-pose arm alignment (VRM normalized rest pose is T-pose: leftArm +X, rightArm -X)
  const armAlignQ = {};
  const _pA = new THREE.Vector3();
  const _pB = new THREE.Vector3();
  const armSpecs = [
    ['leftUpperArm', 'leftLowerArm', new THREE.Vector3(1, 0, 0)],
    ['leftLowerArm', 'leftHand', new THREE.Vector3(1, 0, 0)],
    ['rightUpperArm', 'rightLowerArm', new THREE.Vector3(-1, 0, 0)],
    ['rightLowerArm', 'rightHand', new THREE.Vector3(-1, 0, 0)]
  ];
  for (const [pSlot, cSlot, tPoseDir] of armSpecs) {
    const tP = targetBones[pSlot];
    const tC = targetBones[cSlot];
    if (!tP || !tC) continue;
    tP.getWorldPosition(_pA);
    tC.getWorldPosition(_pB);
    const dir = _pB.clone().sub(_pA).applyQuaternion(rootWorldQuatInv).normalize();
    if (dir.lengthSq() > 0.5) {
      armAlignQ[pSlot] = new THREE.Quaternion().setFromUnitVectors(dir, tPoseDir);
    }
  }

  // In VRMA, each track in humanoidTracks.rotation is the local rotation in VRM T-pose normalized hierarchy.
  // Accumulate world deltas down the canonical VRM parent chain.
  const VRM_PARENT_CHAIN = {
    hips: null,
    spine: 'hips',
    chest: 'spine',
    upperChest: 'chest',
    neck: 'upperChest',
    head: 'neck',
    leftShoulder: 'upperChest',
    leftUpperArm: 'leftShoulder',
    leftLowerArm: 'leftUpperArm',
    leftHand: 'leftLowerArm',
    rightShoulder: 'upperChest',
    rightUpperArm: 'rightShoulder',
    rightLowerArm: 'rightUpperArm',
    rightHand: 'rightLowerArm',
    leftUpperLeg: 'hips',
    leftLowerLeg: 'leftUpperLeg',
    leftFoot: 'leftLowerLeg',
    leftToes: 'leftFoot',
    rightUpperLeg: 'hips',
    rightLowerLeg: 'rightUpperLeg',
    rightFoot: 'rightLowerLeg',
    rightToes: 'rightFoot'
  };

  const localTracks = new Map();
  for (const [slot, tr] of rotMap.entries()) {
    if (tr && tr.times && tr.values) localTracks.set(slot, tr);
  }
  if (localTracks.size === 0) return null;

  function sampleTrackQuat(tr, t, outQ) {
    const times = tr.times;
    const vals = tr.values;
    const n = times.length;
    if (n === 0) return outQ.identity();
    if (n === 1 || t <= times[0]) return outQ.set(vals[0], vals[1], vals[2], vals[3]);
    if (t >= times[n - 1]) {
      const b = (n - 1) * 4;
      return outQ.set(vals[b], vals[b + 1], vals[b + 2], vals[b + 3]);
    }
    let lo = 0, hi = n - 1;
    while (lo + 1 < hi) {
      const mid = (lo + hi) >> 1;
      if (times[mid] <= t) lo = mid;
      else hi = mid;
    }
    const span = Math.max(1e-6, times[hi] - times[lo]);
    const alpha = clamp((t - times[lo]) / span, 0, 1);
    const b0 = lo * 4, b1 = hi * 4;
    const q0 = new THREE.Quaternion(vals[b0], vals[b0 + 1], vals[b0 + 2], vals[b0 + 3]);
    const q1 = new THREE.Quaternion(vals[b1], vals[b1 + 1], vals[b1 + 2], vals[b1 + 3]);
    return outQ.copy(q0).slerp(q1, alpha);
  }

  function evalWorldDeltaAt(slot, t) {
    const chain = [];
    let cur = slot;
    while (cur) {
      chain.push(cur);
      cur = VRM_PARENT_CHAIN[cur] || null;
    }
    const acc = new THREE.Quaternion();
    const tmp = new THREE.Quaternion();
    for (let i = chain.length - 1; i >= 0; i--) {
      const tr = localTracks.get(chain[i]);
      if (tr) {
        sampleTrackQuat(tr, t, tmp);
        acc.multiply(tmp);
      }
    }
    if (armAlignQ[slot]) acc.multiply(armAlignQ[slot]);
    return acc;
  }

  const outTracks = [];
  const _qParentWorld0 = new THREE.Quaternion();
  const _qParentWorld0Inv = new THREE.Quaternion();
  const _q = new THREE.Quaternion();

  for (const [slot, tr] of localTracks.entries()) {
    const node = targetBones[slot];
    if (!node || !node.name) continue;
    const qLocal0 = (humanoidBones.restQuats?.[slot] || node.quaternion).clone();

    let ancSlot = null;
    let p = node.parent;
    while (p && p !== targetRoot) {
      const s = nodeToSlot.get(p);
      if (s && localTracks.has(s)) {
        ancSlot = s;
        break;
      }
      p = p.parent;
    }

    if (node.parent) {
      node.parent.getWorldQuaternion(_qParentWorld0);
      _qParentWorld0.premultiply(rootWorldQuatInv);
    } else {
      _qParentWorld0.identity();
    }
    _qParentWorld0Inv.copy(_qParentWorld0).invert();

    const times = Float32Array.from(tr.times);
    const outVals = new Float32Array(times.length * 4);
    for (let f = 0; f < times.length; f++) {
      const t = times[f];
      const dChild = evalWorldDeltaAt(slot, t);
      const dAncInv = ancSlot ? evalWorldDeltaAt(ancSlot, t).invert() : new THREE.Quaternion();
      _q.copy(_qParentWorld0Inv)
        .multiply(dAncInv)
        .multiply(dChild)
        .multiply(_qParentWorld0)
        .multiply(qLocal0);
      const b = f * 4;
      outVals[b] = _q.x;
      outVals[b + 1] = _q.y;
      outVals[b + 2] = _q.z;
      outVals[b + 3] = _q.w;
    }
    outTracks.push(new THREE.QuaternionKeyframeTrack(`${node.name}.quaternion`, times, outVals));
  }

  if (outTracks.length === 0) return null;
  const duration = vrmAnim.duration || outTracks.reduce((mx, tr) => Math.max(mx, tr.times.length ? tr.times[tr.times.length - 1] : 0), 0);
  return new THREE.AnimationClip(url, duration, outTracks);
}

/**
 * Unified external clip loader & cache for generic .fbx / .glb rigged avatars:
 * - Supports external `.fbx` & `.glb` skeletal clips (strips bone namespace prefixes like
 *   `mixamorig:` / `Armature|` / `RootNode.`, maps to targetRoot's actual Bone names, and
 *   eliminates horizontal X/Z root drift while preserving exact FBX/GLB vertical Y motion units!)
 * - Transparently falls back to `.bvh` / `.vrma` humanoid retargeting when a state uses
 *   shared `/packs/_animations/...` clips and `humanoidBones.hasRig` is true.
 */
export async function loadExternalClipForGenericModel(clipUrl, targetRoot, humanoidBones = null, options = {}) {
  if (!clipUrl || typeof clipUrl !== 'string' || !targetRoot) return null;
  const cleanUrl = clipUrl.split('?')[0].toLowerCase();
  const isFbxOrGlb = cleanUrl.endsWith('.fbx') || cleanUrl.endsWith('.glb') || cleanUrl.endsWith('.gltf');
  const isBvh = cleanUrl.endsWith('.bvh');
  const isVrma = cleanUrl.endsWith('.vrma');
  if (!isFbxOrGlb && !isBvh && !isVrma) return null;

  const modelKey = options.modelKey || targetRoot.uuid || 'generic';
  const cacheKey = `${modelKey}::generic::${clipUrl}`;
  if (retargetedClipCache.has(cacheKey)) {
    return retargetedClipCache.get(cacheKey);
  }

  const promise = (async () => {
    if (isBvh) {
      return await retargetBVHToGenericRig(clipUrl, targetRoot, humanoidBones);
    }
    if (isVrma) {
      return await retargetVRMAToGenericRig(clipUrl, targetRoot, humanoidBones);
    }

    const rawData = await fetchRawGenericAnimFile(clipUrl);
    const rawClips = rawData?.animations || [];
    if (rawClips.length === 0) return null;
    const srcClip = (options.slotHint ? pickEmbeddedGlbClip(rawClips, options.slotHint) : null) || rawClips[0];
    if (!srcClip) return null;

    // Build target bone lookup maps (real Bone nodes prioritized over wrapper Groups/Meshes)
    const byExact = new Map();
    const bySanitized = new Map();
    const byLower = new Map();
    const byBare = new Map();
    const byCanonical = new Map();

    const boneFirst = [];
    const otherNodes = [];
    targetRoot.traverse((obj) => {
      if (!obj || !obj.name || obj.isMesh || obj.isSkinnedMesh) return;
      if (obj.isBone || obj.type === 'Bone') boneFirst.push(obj);
      else otherNodes.push(obj);
    });

    if (humanoidBones?.bones) {
      for (const [slot, node] of Object.entries(humanoidBones.bones)) {
        if (node) byCanonical.set(slot, node);
      }
    }

    for (const node of [...boneFirst, ...otherNodes]) {
      if (!byExact.has(node.name)) byExact.set(node.name, node);
      const san = THREE.PropertyBinding.sanitizeNodeName(node.name);
      if (san && !bySanitized.has(san)) bySanitized.set(san, node);
      if (node.userData?.originalName) {
        const orig = String(node.userData.originalName);
        if (!byExact.has(orig)) byExact.set(orig, node);
        const origSan = THREE.PropertyBinding.sanitizeNodeName(orig);
        if (origSan && !bySanitized.has(origSan)) bySanitized.set(origSan, node);
        const origBare = normalizeBareBoneLookupKey(orig);
        if (origBare && !byBare.has(origBare)) byBare.set(origBare, node);
      }
      const low = node.name.toLowerCase();
      if (!byLower.has(low)) byLower.set(low, node);
      const bare = normalizeBareBoneLookupKey(node.name);
      if (bare && !byBare.has(bare)) byBare.set(bare, node);
      const canon = resolveVRMBoneName(node.name) || resolveVRMBoneName(node.userData?.originalName);
      if (canon && !byCanonical.has(canon)) byCanonical.set(canon, node);
    }

    const resolveTargetNode = (rawTrackNode) => {
      if (!rawTrackNode) return null;
      if (byExact.has(rawTrackNode)) return byExact.get(rawTrackNode);
      const stripped = stripBoneNamespacePrefix(rawTrackNode);
      if (byExact.has(stripped)) return byExact.get(stripped);
      const san = THREE.PropertyBinding.sanitizeNodeName(stripped);
      if (bySanitized.has(san)) return bySanitized.get(san);
      const low = stripped.toLowerCase();
      if (byLower.has(low)) return byLower.get(low);
      const bare = normalizeBareBoneLookupKey(rawTrackNode);
      if (bare && byBare.has(bare)) return byBare.get(bare);
      const canon = resolveVRMBoneName(rawTrackNode);
      if (canon && byCanonical.has(canon)) return byCanonical.get(canon);
      return null;
    };

    const hipsNode = humanoidBones?.bones?.hips || byCanonical.get('hips') || null;
    // Detect gross 100x cm<->m mismatch ONLY if avatar is in meters (~1) and clip is in cm (~100) or vice-versa;
    // for same-unit FBX+FBX or GLB+GLB, unitScale stays strictly 1.0!
    let unitScale = 1.0;
    if (hipsNode) {
      const targetRestPos = humanoidBones?.restPositions?.hips || hipsNode.position;
      const targetLen = targetRestPos ? targetRestPos.length() : 0;
      const hipsPosTr = srcClip.tracks.find((tr) => {
        const sp = splitTrackNodeAndProperty(tr.name);
        return sp && sp.propPart === 'position' && resolveTargetNode(sp.nodePart) === hipsNode && tr.values?.length >= 3;
      });
      if (hipsPosTr && targetLen > 0.01) {
        const clipLen = Math.hypot(hipsPosTr.values[0], hipsPosTr.values[1], hipsPosTr.values[2]);
        if (clipLen > 0.01) {
          const ratio = targetLen / clipLen;
          if (ratio < 0.02 || ratio > 50.0) {
            unitScale = ratio;
          }
        }
      }
    }

    const clonedClip = srcClip.clone();
    const mappedTracks = [];

    for (const track of clonedClip.tracks) {
      const sp = splitTrackNodeAndProperty(track.name);
      if (!sp) continue;
      const targetNode = resolveTargetNode(sp.nodePart);
      if (!targetNode || !targetNode.name) continue;

      const isHipsOrRoot = (targetNode === hipsNode)
        || resolveVRMBoneName(targetNode.name) === 'hips'
        || /^(?:root|rootnode|armature|bip0*\d+)$/i.test(stripBoneNamespacePrefix(targetNode.name));

      // Skip root container scale tracks so they don't override modelHolder's normalized framing scale
      if (sp.propPart === 'scale' && (targetNode === targetRoot || /^(?:root|rootnode|armature)$/i.test(targetNode.name))) {
        continue;
      }

      // If avatar & clip had a 100x cm<->m mismatch, skip non-hips child bone translation tracks so limb lengths stay intact
      if (sp.propPart === 'position' && !isHipsOrRoot && unitScale !== 1.0) {
        continue;
      }

      track.name = `${targetNode.name}.${sp.propPart}`;

      if (sp.propPart === 'position' && isHipsOrRoot) {
        mappedTracks.push(stripGenericRootHorizontalDrift(track, targetNode, targetRoot, unitScale));
      } else {
        mappedTracks.push(track);
      }
    }

    if (mappedTracks.length === 0) return null;
    return new THREE.AnimationClip(options.clipName || clipUrl, clonedClip.duration, mappedTracks);
  })().catch((err) => {
    retargetedClipCache.delete(cacheKey);
    throw err;
  });

  setBoundedCache(retargetedClipCache, cacheKey, promise, MAX_CLIP_CACHE_ENTRIES);
  return promise;
}
