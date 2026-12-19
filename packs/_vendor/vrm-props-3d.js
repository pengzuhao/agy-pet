/**
 * AGY-Pet 3D Anime Bone-Mounted Accessories & Autonomous Life Theater Props
 * Built with pure Three.js procedural geometry + custom 4-stop warm anime cel-toon shading.
 *
 * Accessories (`pack.customization.accessories` + dynamic `headphones`):
 *   rice_cooker, whale_tail, maid_headband, cat_ears, cat_tail, starlight,
 *   red_scarf, sunflower_pin, dragon_horns, dragon_wings, dragon_tail, headphones
 *
 * 3D Life & State Props (`working` -> laptop, `sleeping` -> zzz, `autonomousLife` -> prop):
 *   laptop, boba, ramen, coffee, book, music, stars, steam, zzz
 */

import * as THREE from './three.module.min.js';

const _v3A = new THREE.Vector3();
const _v3B = new THREE.Vector3();
const _v3Scale = new THREE.Vector3(1, 1, 1);
const _qA = new THREE.Quaternion();
const _qRestInv = new THREE.Quaternion();
const _qRotY180 = new THREE.Quaternion().setFromAxisAngle(new THREE.Vector3(0, 1, 0), Math.PI);
const _invMat = new THREE.Matrix4();

let sharedToonGradient = null;
function getAnimeToonGradient() {
  if (sharedToonGradient) return sharedToonGradient;
  // Soft 4-step warm cel-shading ramp (never drops to pitch black)
  const data = new Uint8Array([148, 186, 228, 255]);
  const tex = new THREE.DataTexture(data, 4, 1, THREE.RedFormat);
  tex.minFilter = THREE.NearestFilter;
  tex.magFilter = THREE.NearestFilter;
  tex.generateMipmaps = false;
  tex.needsUpdate = true;
  sharedToonGradient = tex;
  return tex;
}

function makeToonMat(hexColor, opts = {}) {
  const base = new THREE.Color(hexColor);
  const emissive = opts.emissive
    ? new THREE.Color(opts.emissive)
    : base.clone().multiplyScalar(opts.emissiveBoost ?? 0.16);
  return new THREE.MeshToonMaterial({
    color: base,
    gradientMap: getAnimeToonGradient(),
    emissive,
    emissiveIntensity: opts.emissiveIntensity ?? 1.0,
    transparent: !!opts.transparent,
    opacity: opts.opacity ?? 1.0,
    side: opts.doubleSide ? THREE.DoubleSide : THREE.FrontSide,
    depthWrite: opts.depthWrite ?? true
  });
}

function makeGlowMat(hexColor, opacity = 0.85, doubleSide = false) {
  return new THREE.MeshBasicMaterial({
    color: new THREE.Color(hexColor),
    transparent: opacity < 0.999,
    opacity,
    side: doubleSide ? THREE.DoubleSide : THREE.FrontSide,
    depthWrite: opacity >= 0.95
  });
}

/**
 * Builds a faceted 3D 4-point anime star crystal geometry.
 */
function createStar3DGeometry(outerR = 0.045, innerR = 0.016, thickness = 0.014) {
  const verts = [];
  const indices = [];
  // 0: front center, 1: back center, 2..9: 8 ring points alternating outer/inner
  verts.push(0, 0, thickness, 0, 0, -thickness);
  for (let i = 0; i < 8; i++) {
    const a = (i * Math.PI) / 4;
    const r = i % 2 === 0 ? outerR : innerR;
    verts.push(Math.cos(a) * r, Math.sin(a) * r, 0);
  }
  for (let i = 0; i < 8; i++) {
    const curr = 2 + i;
    const next = 2 + ((i + 1) % 8);
    indices.push(0, curr, next);
    indices.push(1, next, curr);
  }
  const geo = new THREE.BufferGeometry();
  geo.setAttribute('position', new THREE.Float32BufferAttribute(verts, 3));
  geo.setIndex(indices);
  geo.computeVertexNormals();
  return geo;
}

/**
 * Builds a sculpted 3D 'Z' glyph from three rounded bars.
 */
function create3DZLetter(size = 0.036, mat) {
  const g = new THREE.Group();
  const barT = size * 0.20;
  const depth = size * 0.18;
  const topBar = new THREE.Mesh(new THREE.BoxGeometry(size, barT, depth), mat);
  topBar.position.y = size * 0.42;
  const botBar = new THREE.Mesh(new THREE.BoxGeometry(size, barT, depth), mat);
  botBar.position.y = -size * 0.42;
  const diagLen = size * 1.12;
  const diagBar = new THREE.Mesh(new THREE.BoxGeometry(diagLen, barT * 0.92, depth * 0.95), mat);
  diagBar.rotation.z = Math.PI * 0.24;
  g.add(topBar, botBar, diagBar);
  return g;
}

function disposeObject3D(root) {
  if (!root) return;
  const geometries = new Set();
  const materials = new Set();
  root.traverse((obj) => {
    if (obj.geometry) geometries.add(obj.geometry);
    if (obj.material) {
      if (Array.isArray(obj.material)) obj.material.forEach((m) => materials.add(m));
      else materials.add(obj.material);
    }
  });
  for (const g of geometries) g.dispose?.();
  for (const m of materials) {
    // Do not dispose sharedToonGradient texture
    if (m.map && m.map !== sharedToonGradient) m.map.dispose?.();
    m.dispose?.();
  }
}

// ============================================================================
// CHARACTER-SIGNATURE 3D ACCESSORY BUILDERS
// Standardized Bone Anchor Frame:
//   +Y = Up, +Z = Character Forward (face/chest), -Z = Back, +X = Character Left
// ============================================================================

function buildRiceCooker(metrics) {
  const s = metrics.unitScale * 1.38;
  const anchor = new THREE.Group();
  const holder = new THREE.Group();
  // Placed cozily on the floor right beside dafeiyu so her full maid dress never clips AND the giant pot stands out!
  holder.position.set(0.24 * metrics.unitScale, 0.115 * s, 0.14 * metrics.unitScale);
  holder.rotation.y = -0.32;
  anchor.add(holder);

  const potMat = makeToonMat(0xFFFDF8, { emissive: 0xF1F5F9, emissiveIntensity: 0.16 });
  const accentBandMat = makeToonMat(0x93C5FD, { emissive: 0x3B82F6, emissiveIntensity: 0.22 });
  const rimMat = makeToonMat(0x94A3B8, { emissive: 0x64748B, emissiveIntensity: 0.15 });
  const footMat = makeToonMat(0x334155, { emissive: 0x1E293B, emissiveIntensity: 0.12 });
  const panelMat = makeToonMat(0x1E293B, { emissive: 0x0F172A, emissiveIntensity: 0.1 });
  const ledWarmMat = makeGlowMat(0xFB923C, 0.96);
  const ledGreenMat = makeGlowMat(0x34D399, 0.85);
  const riceMat = makeToonMat(0xFFFBEB, { emissive: 0xFEF08A, emissiveIntensity: 0.22 });
  const steamMat = makeGlowMat(0xE0F2FE, 0.48);

  // Plump rounded giant cooker pot body + cute blue ocean stripe & dark feet for crisp contrast on white & dark desktops
  const body = new THREE.Mesh(new THREE.CylinderGeometry(0.118 * s, 0.098 * s, 0.138 * s, 26), potMat);
  holder.add(body);

  const stripe = new THREE.Mesh(new THREE.CylinderGeometry(0.114 * s, 0.109 * s, 0.024 * s, 26), accentBandMat);
  stripe.position.y = -0.032 * s;
  holder.add(stripe);

  for (const fx of [-0.058, 0.058]) {
    for (const fz of [-0.052, 0.052]) {
      const ft = new THREE.Mesh(new THREE.CylinderGeometry(0.015 * s, 0.012 * s, 0.022 * s, 10), footMat);
      ft.position.set(fx * s, -0.078 * s, fz * s);
      holder.add(ft);
    }
  }

  const bottomCap = new THREE.Mesh(new THREE.SphereGeometry(0.096 * s, 20, 12, 0, Math.PI * 2, Math.PI * 0.5, Math.PI * 0.5), potMat);
  bottomCap.position.y = -0.066 * s;
  bottomCap.scale.y = 0.32;
  holder.add(bottomCap);

  // Cute side handles
  const handleGeo = new THREE.TorusGeometry(0.024 * s, 0.008 * s, 10, 16, Math.PI);
  for (const side of [-1, 1]) {
    const h = new THREE.Mesh(handleGeo, rimMat);
    h.position.set(side * 0.112 * s, 0.015 * s, 0);
    h.rotation.z = side * -Math.PI * 0.5;
    holder.add(h);
  }

  // Fluffy snow-white rice mound brimming slightly under cozy slightly-ajar lid
  const riceMound = new THREE.Mesh(new THREE.SphereGeometry(0.104 * s, 20, 14, 0, Math.PI * 2, 0, Math.PI * 0.55), riceMat);
  riceMound.position.y = 0.056 * s;
  riceMound.scale.y = 0.55;
  holder.add(riceMound);

  for (let i = 0; i < 6; i++) {
    const a = (i / 6) * Math.PI * 2;
    const puff = new THREE.Mesh(new THREE.SphereGeometry(0.032 * s, 12, 10), riceMat);
    puff.position.set(Math.cos(a) * 0.062 * s, 0.072 * s, Math.sin(a) * 0.062 * s);
    puff.scale.y = 0.68;
    holder.add(puff);
  }

  // Domed lid tilted playfully open at back so fluffy rice & steam peek out!
  const lidGroup = new THREE.Group();
  lidGroup.position.set(0, 0.078 * s, -0.065 * s);
  lidGroup.rotation.x = -0.34;
  const lidDome = new THREE.Mesh(new THREE.SphereGeometry(0.112 * s, 22, 14, 0, Math.PI * 2, 0, Math.PI * 0.48), potMat);
  lidDome.position.set(0, 0, 0.065 * s);
  lidDome.scale.y = 0.52;
  const lidRim = new THREE.Mesh(new THREE.TorusGeometry(0.110 * s, 0.007 * s, 10, 24), rimMat);
  lidRim.rotation.x = Math.PI * 0.5;
  lidRim.position.set(0, 0.003 * s, 0.065 * s);
  const lidKnob = new THREE.Mesh(new THREE.CylinderGeometry(0.022 * s, 0.026 * s, 0.014 * s, 14), rimMat);
  lidKnob.position.set(0, 0.055 * s, 0.065 * s);
  lidGroup.add(lidDome, lidRim, lidKnob);
  holder.add(lidGroup);

  // Front rounded black digital control panel + warm-orange keep-warm LED
  const panel = new THREE.Mesh(new THREE.BoxGeometry(0.078 * s, 0.052 * s, 0.016 * s), panelMat);
  panel.position.set(0, 0.004 * s, 0.108 * s);
  panel.rotation.x = -0.08;
  holder.add(panel);

  const warmLed = new THREE.Mesh(new THREE.SphereGeometry(0.009 * s, 10, 10), ledWarmMat);
  warmLed.position.set(-0.018 * s, 0.010 * s, 0.117 * s);
  const cookLed = new THREE.Mesh(new THREE.SphereGeometry(0.006 * s, 10, 10), ledGreenMat);
  cookLed.position.set(0.018 * s, 0.010 * s, 0.117 * s);
  holder.add(warmLed, cookLed);

  // Continuous 60fps rising & dissolving 3D translucent steam puffs
  const steamPuffs = [];
  const puffGeo = new THREE.SphereGeometry(0.026 * s, 12, 10);
  for (let i = 0; i < 6; i++) {
    const pMat = steamMat.clone();
    const puff = new THREE.Mesh(puffGeo, pMat);
    holder.add(puff);
    steamPuffs.push({ mesh: puff, mat: pMat, phase: i / 6 });
  }

  return {
    slot: 'floor',
    group: anchor,
    update(dt, tSec, ctx) {
      const bob = Math.sin(tSec * 2.4) * 0.004 * s;
      const walkRock = ctx.isWalking ? Math.sin(tSec * 9.0) * 0.05 : 0;
      holder.position.y = (ctx.isAirborne ? 0.26 * s : 0.115 * s) + bob;
      holder.rotation.z = Math.sin(tSec * 1.6) * 0.025 + walkRock;
      lidGroup.rotation.x = -0.34 - Math.abs(Math.sin(tSec * 2.8)) * 0.07;
      ledWarmMat.opacity = 0.72 + Math.sin(tSec * 4.2) * 0.26;

      for (let i = 0; i < steamPuffs.length; i++) {
        const sp = steamPuffs[i];
        sp.phase = (sp.phase + dt * 0.44) % 1.0;
        const p = sp.phase;
        const angle = i * 1.7 + tSec * 1.5;
        sp.mesh.position.set(
          Math.sin(angle) * (0.018 + p * 0.032) * s,
          (0.088 + p * 0.19) * s,
          (0.015 + Math.cos(angle * 0.8) * 0.018) * s
        );
        const sc = 0.55 + p * 1.15;
        sp.mesh.scale.set(sc, sc * 0.86, sc);
        const alpha = p < 0.22 ? (p / 0.22) : (1 - (p - 0.22) / 0.78);
        sp.mat.opacity = Math.max(0, alpha * 0.46);
      }
    }
  };
}

function buildWhaleTail(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();
  const rootPivot = new THREE.Group();
  rootPivot.position.set(0, -0.03 * s, -0.09 * s);
  anchor.add(rootPivot);

  const blueMat = makeToonMat(0x3B82F6, { emissive: 0x1D4ED8, emissiveIntensity: 0.18 });
  const bellyMat = makeToonMat(0xF8FAFC, { emissive: 0xE0F2FE, emissiveIntensity: 0.22 });

  // Segmented chubby curved whale tail
  const seg1 = new THREE.Group();
  const m1Top = new THREE.Mesh(new THREE.CylinderGeometry(0.036 * s, 0.048 * s, 0.11 * s, 14), blueMat);
  m1Top.rotation.x = Math.PI * 0.38;
  m1Top.position.set(0, -0.02 * s, -0.045 * s);
  const m1Belly = new THREE.Mesh(new THREE.CylinderGeometry(0.030 * s, 0.040 * s, 0.105 * s, 12), bellyMat);
  m1Belly.rotation.x = Math.PI * 0.38;
  m1Belly.position.set(0, -0.028 * s, -0.042 * s);
  seg1.add(m1Top, m1Belly);
  rootPivot.add(seg1);

  const seg2 = new THREE.Group();
  seg2.position.set(0, -0.042 * s, -0.092 * s);
  const m2 = new THREE.Mesh(new THREE.CylinderGeometry(0.022 * s, 0.035 * s, 0.095 * s, 14), blueMat);
  m2.rotation.x = Math.PI * 0.54;
  m2.position.set(0, 0.005 * s, -0.042 * s);
  seg2.add(m2);

  // Adorable plump horizontal whale flukes
  const flukePivot = new THREE.Group();
  flukePivot.position.set(0, 0.015 * s, -0.088 * s);
  const flukeGeo = new THREE.SphereGeometry(0.056 * s, 14, 12);
  for (const side of [-1, 1]) {
    const fl = new THREE.Mesh(flukeGeo, blueMat);
    fl.scale.set(1.15, 0.28, 0.68);
    fl.position.set(side * 0.046 * s, 0, -0.016 * s);
    fl.rotation.y = side * -0.38;
    fl.rotation.z = side * 0.14;
    flukePivot.add(fl);
  }
  seg2.add(flukePivot);
  seg1.add(seg2);

  return {
    slot: 'hips',
    group: anchor,
    update(dt, tSec, ctx) {
      const happyBoost = (ctx.state === 'happy' || ctx.isWalking) ? 2.1 : 1.0;
      const freq = 3.1 * happyBoost;
      rootPivot.rotation.y = Math.sin(tSec * freq) * 0.24 * (ctx.state === 'happy' ? 1.4 : 1.0);
      rootPivot.rotation.x = Math.cos(tSec * freq * 0.7) * 0.10;
      seg2.rotation.y = Math.sin(tSec * freq - 0.65) * 0.28;
      flukePivot.rotation.x = Math.sin(tSec * freq * 1.2 - 1.1) * 0.22;
    }
  };
}

function buildMaidHeadband(metrics) {
  const hs = metrics.headPropScale;
  const crownY = metrics.crownOffset;
  const anchor = new THREE.Group();

  const laceMat = makeToonMat(0xFFFFFF, { emissive: 0xF0F9FF, emissiveIntensity: 0.25, doubleSide: true });
  const ribbonMat = makeToonMat(0x2563EB, { emissive: 0x1D4ED8, emissiveIntensity: 0.20 });
  const finMat = makeToonMat(0x7DD3FC, { emissive: 0x38BDF8, emissiveIntensity: 0.26, transparent: true, opacity: 0.88, doubleSide: true });

  const bandGroup = new THREE.Group();
  bandGroup.position.set(0, crownY * 0.66, 0.008 * hs);
  anchor.add(bandGroup);

  // Main blue headband arc + white pleated lace frill scallops
  const baseArc = new THREE.Mesh(new THREE.TorusGeometry(0.112 * hs, 0.009 * hs, 10, 28, Math.PI * 0.92), ribbonMat);
  baseArc.rotation.z = Math.PI * 0.04;
  bandGroup.add(baseArc);

  const scallopGeo = new THREE.SphereGeometry(0.019 * hs, 10, 8);
  const count = 13;
  for (let i = 0; i < count; i++) {
    const frac = i / (count - 1);
    const ang = Math.PI * 0.08 + frac * Math.PI * 0.84;
    const r = 0.120 * hs;
    const frill = new THREE.Mesh(scallopGeo, laceMat);
    const sizeCurve = 0.72 + Math.sin(frac * Math.PI) * 0.48;
    frill.scale.set(sizeCurve, sizeCurve * 1.15, 0.36);
    frill.position.set(Math.cos(ang) * r, Math.sin(ang) * r, -0.004 * hs);
    frill.rotation.z = ang - Math.PI * 0.5;
    bandGroup.add(frill);
  }

  // Cute blue side bows + fluttering translucent little fish-fin ear clips
  const fins = [];
  const finGeo = new THREE.ConeGeometry(0.026 * hs, 0.062 * hs, 5);
  for (const side of [-1, 1]) {
    const bow = new THREE.Mesh(new THREE.OctahedronGeometry(0.018 * hs, 0), ribbonMat);
    bow.scale.set(1.3, 0.8, 0.6);
    bow.position.set(side * 0.114 * hs, 0.015 * hs, 0.014 * hs);
    bandGroup.add(bow);

    const finPivot = new THREE.Group();
    finPivot.position.set(side * 0.118 * hs, -0.018 * hs, 0.012 * hs);
    const fin = new THREE.Mesh(finGeo, finMat);
    fin.scale.set(0.45, 1.0, 1.0);
    fin.rotation.z = side * -1.12;
    fin.rotation.y = side * -0.25;
    fin.position.set(side * 0.022 * hs, 0.006 * hs, 0);
    finPivot.add(fin);
    bandGroup.add(finPivot);
    fins.push({ pivot: finPivot, side });
  }

  return {
    slot: 'head',
    group: anchor,
    update(dt, tSec, ctx) {
      const flutter = Math.sin(tSec * (ctx.state === 'happy' ? 9.0 : 4.2)) * 0.14;
      for (const f of fins) {
        f.pivot.rotation.z = f.side * flutter;
      }
    }
  };
}

function buildCatEars(metrics) {
  const hs = metrics.headPropScale;
  const crownY = metrics.crownOffset;
  const anchor = new THREE.Group();

  const outerMat = makeToonMat(0x5B21B6, { emissive: 0x3B0764, emissiveIntensity: 0.20 });
  const innerMat = makeToonMat(0xF9A8D4, { emissive: 0xF472B6, emissiveIntensity: 0.25 });

  const outerGeo = new THREE.ConeGeometry(0.044 * hs, 0.095 * hs, 4);
  const innerGeo = new THREE.ConeGeometry(0.027 * hs, 0.068 * hs, 4);

  const ears = [];
  for (const side of [-1, 1]) {
    const pivot = new THREE.Group();
    pivot.position.set(side * 0.074 * hs, crownY * 0.86, 0.010 * hs);
    const baseRotZ = side * -0.34;
    const baseRotX = 0.10;
    pivot.rotation.set(baseRotX, side * 0.18, baseRotZ);

    const outer = new THREE.Mesh(outerGeo, outerMat);
    outer.position.y = 0.038 * hs;
    outer.rotation.y = Math.PI * 0.25;
    outer.scale.set(1.0, 1.0, 0.62);

    const inner = new THREE.Mesh(innerGeo, innerMat);
    inner.position.set(0, 0.034 * hs, 0.012 * hs);
    inner.rotation.y = Math.PI * 0.25;
    inner.scale.set(0.92, 1.0, 0.45);

    pivot.add(outer, inner);
    anchor.add(pivot);
    ears.push({ pivot, side, baseRotZ, twitchTime: 0, twitchDur: 0.26 });
  }

  let nextTwitchAt = 1.6 + Math.random() * 2.4;

  return {
    slot: 'head',
    group: anchor,
    update(dt, tSec, ctx) {
      if (tSec >= nextTwitchAt) {
        nextTwitchAt = tSec + 2.2 + Math.random() * 3.2;
        const pick = Math.random();
        if (pick < 0.42) ears[0].twitchTime = 0.28;
        else if (pick < 0.84) ears[1].twitchTime = 0.28;
        else { ears[0].twitchTime = 0.28; ears[1].twitchTime = 0.28; }
      }
      const perk = ctx.state === 'jealous' ? -0.22 : (ctx.state === 'happy' ? 0.10 : 0);
      for (const e of ears) {
        let flick = 0;
        if (e.twitchTime > 0) {
          e.twitchTime = Math.max(0, e.twitchTime - dt);
          const p = 1 - e.twitchTime / e.twitchDur;
          flick = Math.sin(p * Math.PI * 3) * 0.34 * (1 - p);
        }
        const breath = Math.sin(tSec * 2.1 + e.side) * 0.03;
        e.pivot.rotation.z = e.baseRotZ + e.side * (flick + perk + breath);
      }
    }
  };
}

function buildCatTail(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();
  const basePivot = new THREE.Group();
  basePivot.position.set(0, -0.02 * s, -0.088 * s);
  anchor.add(basePivot);

  const tailMat = makeToonMat(0x6D28D9, { emissive: 0x4C1D95, emissiveIntensity: 0.20 });
  const tipMat = makeToonMat(0xF9A8D4, { emissive: 0xF472B6, emissiveIntensity: 0.26 });

  const joints = [];
  let parent = basePivot;
  const segCount = 5;
  const segLen = 0.072 * s;
  for (let i = 0; i < segCount; i++) {
    const j = new THREE.Group();
    if (i > 0) j.position.set(0, segLen * 0.72, -segLen * 0.58);
    const r = (0.019 - i * 0.0018) * s;
    const mat = i === segCount - 1 ? tipMat : tailMat;
    const cyl = new THREE.Mesh(new THREE.CylinderGeometry(r * 0.92, r, segLen * 1.08, 10), mat);
    cyl.rotation.x = -Math.PI * 0.28;
    cyl.position.set(0, segLen * 0.36, -segLen * 0.29);
    const cap = new THREE.Mesh(new THREE.SphereGeometry(r * 0.96, 10, 8), mat);
    cap.position.set(0, segLen * 0.72, -segLen * 0.58);
    j.add(cyl, cap);
    parent.add(j);
    joints.push(j);
    parent = j;
  }

  return {
    slot: 'hips',
    group: anchor,
    update(dt, tSec, ctx) {
      const fast = (ctx.state === 'happy' || ctx.state === 'jealous') ? 2.1 : 1.0;
      const freq = 2.4 * fast;
      for (let i = 0; i < joints.length; i++) {
        const phase = tSec * freq - i * 0.55;
        const amp = (0.16 + i * 0.055) * (ctx.state === 'jealous' ? 1.45 : 1.0);
        joints[i].rotation.y = Math.sin(phase) * amp;
        joints[i].rotation.x = (i < 2 ? -0.18 : 0.22) + Math.cos(phase * 0.7) * 0.07;
      }
    }
  };
}

function buildStarlightOrbit(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();

  const starGeo = createStar3DGeometry(0.030 * s, 0.011 * s, 0.009 * s);
  const palette = [0xFDE047, 0xF472B6, 0xC4B5FD, 0xF9A8D4, 0xFBBF24];
  const stars = [];

  for (let i = 0; i < 5; i++) {
    const mat = makeToonMat(palette[i % palette.length], {
      emissive: palette[i % palette.length],
      emissiveIntensity: 0.52
    });
    const mesh = new THREE.Mesh(starGeo, mat);
    anchor.add(mesh);
    stars.push({
      mesh,
      baseAngle: (i / 5) * Math.PI * 2,
      radius: (0.23 + (i % 2) * 0.045) * s,
      yOffset: (-0.08 + i * 0.085) * s,
      speed: 0.68 + (i % 3) * 0.14
    });
  }

  return {
    slot: 'chest',
    group: anchor,
    update(dt, tSec, ctx) {
      const speedMult = ctx.state === 'happy' ? 1.85 : 1.0;
      for (let i = 0; i < stars.length; i++) {
        const st = stars[i];
        const ang = st.baseAngle + tSec * st.speed * speedMult;
        st.mesh.position.set(
          Math.cos(ang) * st.radius,
          st.yOffset + Math.sin(tSec * 2.3 + i * 1.3) * 0.028 * s,
          Math.sin(ang) * st.radius * 0.78
        );
        st.mesh.rotation.y = tSec * 1.9 + i;
        st.mesh.rotation.z = Math.sin(tSec * 2.6 + i) * 0.25;
        const pulse = 0.80 + Math.sin(tSec * 4.4 + i * 1.5) * 0.24;
        st.mesh.scale.setScalar(pulse);
      }
    }
  };
}

function buildRedScarf(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();

  const redMat = makeToonMat(0xDC2626, { emissive: 0x991B1B, emissiveIntensity: 0.22 });
  const deepRedMat = makeToonMat(0xB91C1C, { emissive: 0x7F1D1D, emissiveIntensity: 0.18 });

  // Double cozy knitted neck loops
  const loop1 = new THREE.Mesh(new THREE.TorusGeometry(0.074 * s, 0.024 * s, 12, 24), redMat);
  loop1.rotation.x = Math.PI * 0.52;
  loop1.position.set(0, -0.014 * s, 0.012 * s);

  const loop2 = new THREE.Mesh(new THREE.TorusGeometry(0.080 * s, 0.020 * s, 12, 24), deepRedMat);
  loop2.rotation.x = Math.PI * 0.48;
  loop2.rotation.y = 0.12;
  loop2.position.set(0, -0.032 * s, 0.016 * s);
  anchor.add(loop1, loop2);

  // Two draped front tails + cute fringe tassels
  const tails = [];
  for (let i = 0; i < 2; i++) {
    const side = i === 0 ? -1 : 1;
    const len = (i === 0 ? 0.165 : 0.135) * s;
    const pivot = new THREE.Group();
    pivot.position.set(side * 0.026 * s, -0.036 * s, 0.078 * s);

    const cloth = new THREE.Mesh(new THREE.BoxGeometry(0.040 * s, len, 0.013 * s), i === 0 ? redMat : deepRedMat);
    cloth.position.y = -len * 0.5;
    pivot.add(cloth);

    for (let t = -1; t <= 1; t++) {
      const fringe = new THREE.Mesh(new THREE.CylinderGeometry(0.0035 * s, 0.0035 * s, 0.022 * s, 6), redMat);
      fringe.position.set(t * 0.011 * s, -len - 0.010 * s, 0);
      pivot.add(fringe);
    }

    anchor.add(pivot);
    tails.push({ pivot, side, baseX: -0.14 - i * 0.05 });
  }

  return {
    slot: 'neck',
    group: anchor,
    update(dt, tSec, ctx) {
      const walkSwing = ctx.isWalking ? Math.sin(tSec * 8.5) * 0.18 : 0;
      const dragSwing = clampVal(-ctx.dragVx * 0.00025, -0.35, 0.35);
      for (let i = 0; i < tails.length; i++) {
        const tl = tails[i];
        tl.pivot.rotation.x = tl.baseX - Math.abs(Math.sin(tSec * 1.9 + i)) * 0.05 - Math.abs(walkSwing) * 0.4;
        tl.pivot.rotation.z = tl.side * 0.08 + Math.sin(tSec * 2.2 + i * 1.1) * 0.04 + walkSwing * (i === 0 ? 1 : -0.7) + dragSwing;
      }
    }
  };
}

function buildSunflowerPin(metrics) {
  const hs = metrics.headPropScale;
  const crownY = metrics.crownOffset;
  const anchor = new THREE.Group();

  const pinGroup = new THREE.Group();
  // Positioned gracefully at her left hair temple (+X in standardized frame = viewer's right)
  pinGroup.position.set(0.098 * hs, crownY * 0.56, 0.052 * hs);
  pinGroup.rotation.set(-0.12, 0.52, -0.18);
  anchor.add(pinGroup);

  const petalMat = makeToonMat(0xFBBF24, { emissive: 0xF59E0B, emissiveIntensity: 0.32 });
  const centerMat = makeToonMat(0x78350F, { emissive: 0x451A03, emissiveIntensity: 0.15 });
  const pearlMat = makeToonMat(0xFFFBEB, { emissive: 0xFEF3C7, emissiveIntensity: 0.35 });

  const centerDisk = new THREE.Mesh(new THREE.SphereGeometry(0.016 * hs, 12, 10), centerMat);
  centerDisk.scale.z = 0.48;
  pinGroup.add(centerDisk);

  const petalGeo = new THREE.SphereGeometry(0.012 * hs, 8, 8);
  const numPetals = 12;
  for (let i = 0; i < numPetals; i++) {
    const a = (i / numPetals) * Math.PI * 2;
    const petal = new THREE.Mesh(petalGeo, petalMat);
    petal.scale.set(0.58, 1.38, 0.32);
    petal.position.set(Math.cos(a) * 0.022 * hs, Math.sin(a) * 0.022 * hs, -0.002 * hs);
    petal.rotation.z = a - Math.PI * 0.5;
    pinGroup.add(petal);
  }

  // Delicate dangling pearl drop
  const pearlPivot = new THREE.Group();
  pearlPivot.position.set(0, -0.024 * hs, 0.002 * hs);
  const chain = new THREE.Mesh(new THREE.CylinderGeometry(0.0018 * hs, 0.0018 * hs, 0.018 * hs, 6), petalMat);
  chain.position.y = -0.009 * hs;
  const pearl = new THREE.Mesh(new THREE.SphereGeometry(0.0085 * hs, 10, 10), pearlMat);
  pearl.position.y = -0.021 * hs;
  pearlPivot.add(chain, pearl);
  pinGroup.add(pearlPivot);

  return {
    slot: 'head',
    group: anchor,
    update(dt, tSec) {
      pinGroup.rotation.z = -0.18 + Math.sin(tSec * 1.5) * 0.04;
      pearlPivot.rotation.z = Math.sin(tSec * 3.1) * 0.16;
      pearlPivot.rotation.x = Math.cos(tSec * 2.6) * 0.10;
    }
  };
}

function buildDragonHorns(metrics) {
  const hs = metrics.headPropScale;
  const crownY = metrics.crownOffset;
  const anchor = new THREE.Group();

  const hornMat = makeToonMat(0xFAF5FF, { emissive: 0xFEF3C7, emissiveIntensity: 0.28 });
  const tipMat = makeToonMat(0xFDE68A, { emissive: 0xFBBF24, emissiveIntensity: 0.30 });

  for (const side of [-1, 1]) {
    const root = new THREE.Group();
    root.position.set(side * 0.058 * hs, crownY * 0.86, 0.018 * hs);
    root.rotation.set(-0.26, side * 0.18, side * -0.30);

    const s1 = new THREE.Mesh(new THREE.CylinderGeometry(0.012 * hs, 0.019 * hs, 0.055 * hs, 10), hornMat);
    s1.position.y = 0.026 * hs;
    root.add(s1);

    const g2 = new THREE.Group();
    g2.position.y = 0.052 * hs;
    g2.rotation.set(-0.28, 0, side * 0.18);
    const s2 = new THREE.Mesh(new THREE.CylinderGeometry(0.007 * hs, 0.012 * hs, 0.052 * hs, 10), hornMat);
    s2.position.y = 0.025 * hs;
    g2.add(s2);

    // Cute royal coral tine branch
    const tine = new THREE.Mesh(new THREE.ConeGeometry(0.0055 * hs, 0.028 * hs, 8), tipMat);
    tine.position.set(side * 0.011 * hs, 0.024 * hs, -0.006 * hs);
    tine.rotation.z = side * -0.68;
    g2.add(tine);

    const g3 = new THREE.Group();
    g3.position.y = 0.048 * hs;
    g3.rotation.set(-0.22, 0, side * -0.14);
    const tip = new THREE.Mesh(new THREE.ConeGeometry(0.007 * hs, 0.044 * hs, 10), tipMat);
    tip.position.y = 0.021 * hs;
    g3.add(tip);

    g2.add(g3);
    root.add(g2);
    anchor.add(root);
  }

  return {
    slot: 'head',
    group: anchor,
    update() {}
  };
}

function buildDragonWings(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();

  const boneMat = makeToonMat(0xFFFBEB, { emissive: 0xFEF3C7, emissiveIntensity: 0.25 });
  const membraneMat = makeToonMat(0xF5F3FF, {
    emissive: 0xE9D5FF,
    emissiveIntensity: 0.30,
    transparent: true,
    opacity: 0.76,
    doubleSide: true,
    depthWrite: false
  });

  const wings = [];
  for (const side of [-1, 1]) {
    const pivot = new THREE.Group();
    pivot.position.set(side * 0.042 * s, 0.035 * s, -0.088 * s);

    // Upper wing spar + 3 finger spars + translucent pearlescent membrane
    const armLen = 0.165 * s;
    const arm = new THREE.Mesh(new THREE.CylinderGeometry(0.008 * s, 0.013 * s, armLen, 8), boneMat);
    arm.rotation.z = side * -Math.PI * 0.34;
    arm.position.set(side * armLen * 0.44, armLen * 0.24, -0.01 * s);
    pivot.add(arm);

    const claw = new THREE.Mesh(new THREE.ConeGeometry(0.009 * s, 0.026 * s, 6), boneMat);
    claw.position.set(side * armLen * 0.86, armLen * 0.50, 0);
    claw.rotation.z = side * -0.35;
    pivot.add(claw);

    const tipX = side * armLen * 0.86;
    const tipY = armLen * 0.46;
    const fingers = [
      [side * 0.28 * s, 0.11 * s],
      [side * 0.25 * s, -0.02 * s],
      [side * 0.16 * s, -0.11 * s]
    ];

    for (const [fx, fy] of fingers) {
      const dx = fx - tipX;
      const dy = fy - tipY;
      const flen = Math.hypot(dx, dy);
      const spar = new THREE.Mesh(new THREE.CylinderGeometry(0.003 * s, 0.006 * s, flen, 6), boneMat);
      spar.position.set((tipX + fx) * 0.5, (tipY + fy) * 0.5, -0.012 * s);
      spar.rotation.z = Math.atan2(dy, dx) - Math.PI * 0.5;
      pivot.add(spar);
    }

    // Translucent wing membrane fan
    const memVerts = new Float32Array([
      0, -0.02 * s, -0.01 * s,
      tipX, tipY, -0.012 * s,
      fingers[0][0], fingers[0][1], -0.014 * s,

      0, -0.02 * s, -0.01 * s,
      fingers[0][0], fingers[0][1], -0.014 * s,
      fingers[1][0], fingers[1][1], -0.014 * s,

      0, -0.02 * s, -0.01 * s,
      fingers[1][0], fingers[1][1], -0.014 * s,
      fingers[2][0], fingers[2][1], -0.012 * s
    ]);
    const memGeo = new THREE.BufferGeometry();
    memGeo.setAttribute('position', new THREE.BufferAttribute(memVerts, 3));
    memGeo.computeVertexNormals();
    const memMesh = new THREE.Mesh(memGeo, membraneMat);
    pivot.add(memMesh);

    anchor.add(pivot);
    wings.push({ pivot, side });
  }

  return {
    slot: 'upperChest',
    group: anchor,
    update(dt, tSec, ctx) {
      const excited = (ctx.state === 'happy' || ctx.isAirborne);
      const brisk = (ctx.isWalking || ctx.state === 'approval' || ctx.state === 'jealous');
      const freq = excited ? 6.2 : (brisk ? 3.4 : 1.75);
      const flapAmp = excited ? 0.38 : (brisk ? 0.22 : 0.12);
      const baseSweep = excited ? 0.22 : (brisk ? 0.34 : 0.44);
      const flap = Math.sin(tSec * freq) * flapAmp;
      const lift = Math.cos(tSec * freq) * (excited ? 0.08 : 0.03);
      for (const w of wings) {
        w.pivot.rotation.y = w.side * (baseSweep - flap);
        w.pivot.rotation.z = w.side * (excited ? 0.14 : -0.03) + w.side * flap * 0.30;
        w.pivot.rotation.x = lift;
      }
    }
  };
}

function buildDragonTail(metrics) {
  const s = metrics.unitScale;
  const anchor = new THREE.Group();
  const rootPivot = new THREE.Group();
  rootPivot.position.set(0, -0.025 * s, -0.092 * s);
  anchor.add(rootPivot);

  const scaleMat = makeToonMat(0xF8FAFC, { emissive: 0xE2E8F0, emissiveIntensity: 0.22 });
  const crestMat = makeToonMat(0xFDE68A, { emissive: 0xFBBF24, emissiveIntensity: 0.28, doubleSide: true });

  const joints = [];
  let parent = rootPivot;
  const segCount = 5;
  const segLen = 0.076 * s;

  for (let i = 0; i < segCount; i++) {
    const j = new THREE.Group();
    if (i > 0) j.position.set(0, -segLen * 0.28, -segLen * 0.88);
    const rTop = (0.028 - i * 0.0042) * s;
    const rBot = Math.max(0.006 * s, (0.024 - i * 0.0042) * s);

    const cyl = new THREE.Mesh(new THREE.CylinderGeometry(rBot, rTop, segLen, 10), scaleMat);
    cyl.rotation.x = Math.PI * 0.40;
    cyl.position.set(0, -segLen * 0.14, -segLen * 0.44);
    j.add(cyl);

    const crest = new THREE.Mesh(new THREE.ConeGeometry(0.009 * s, 0.024 * s, 4), crestMat);
    crest.position.set(0, rTop * 0.75 - segLen * 0.10, -segLen * 0.44);
    crest.rotation.x = -0.35;
    j.add(crest);

    if (i === segCount - 1) {
      const spade = new THREE.Mesh(createStar3DGeometry(0.032 * s, 0.015 * s, 0.010 * s), crestMat);
      spade.position.set(0, -segLen * 0.26, -segLen * 0.96);
      spade.rotation.x = Math.PI * 0.35;
      j.add(spade);
    }

    parent.add(j);
    joints.push(j);
    parent = j;
  }

  return {
    slot: 'hips',
    group: anchor,
    update(dt, tSec, ctx) {
      const freq = ctx.state === 'happy' ? 3.8 : 1.65;
      for (let i = 0; i < joints.length; i++) {
        const phase = tSec * freq - i * 0.52;
        joints[i].rotation.y = Math.sin(phase) * (0.12 + i * 0.045);
        joints[i].rotation.x = (i >= 2 ? 0.18 : -0.05) + Math.cos(phase * 0.8) * 0.04;
      }
    }
  };
}

function buildHeadphones(metrics) {
  const hs = metrics.headPropScale;
  const crownY = metrics.crownOffset;
  const anchor = new THREE.Group();
  const root = new THREE.Group();
  root.position.set(0, crownY * 0.50, 0.004 * hs);
  anchor.add(root);

  const whiteMat = makeToonMat(0xF8FAFC, { emissive: 0xE2E8F0, emissiveIntensity: 0.22 });
  const padMat = makeToonMat(0xFCE7F3, { emissive: 0xF9A8D4, emissiveIntensity: 0.24 });
  const glowRingMat = makeGlowMat(0x38BDF8, 0.92);

  // Over-head padded headband arc
  const bandRadius = Math.max(0.116 * hs, crownY * 0.56);
  const arc = new THREE.Mesh(new THREE.TorusGeometry(bandRadius, 0.011 * hs, 10, 28, Math.PI * 1.04), whiteMat);
  arc.rotation.z = -Math.PI * 0.02;
  root.add(arc);

  // Left & right wireless Bluetooth earcups + glowing pastel LED rings + tiny kitty accents
  for (const side of [-1, 1]) {
    const cupGroup = new THREE.Group();
    cupGroup.position.set(side * bandRadius, -0.012 * hs, 0.006 * hs);

    const cup = new THREE.Mesh(new THREE.CylinderGeometry(0.036 * hs, 0.032 * hs, 0.026 * hs, 18), whiteMat);
    cup.rotation.z = Math.PI * 0.5;
    cup.scale.z = 1.18;

    const cushion = new THREE.Mesh(new THREE.TorusGeometry(0.028 * hs, 0.010 * hs, 10, 18), padMat);
    cushion.rotation.y = Math.PI * 0.5;
    cushion.position.x = -side * 0.011 * hs;

    const ledRing = new THREE.Mesh(new THREE.TorusGeometry(0.024 * hs, 0.0038 * hs, 8, 20), glowRingMat);
    ledRing.rotation.y = Math.PI * 0.5;
    ledRing.position.x = side * 0.014 * hs;

    cupGroup.add(cup, cushion, ledRing);
    root.add(cupGroup);

    // Cute miniature headphone cat-ear accent on the arc
    const miniEar = new THREE.Mesh(new THREE.ConeGeometry(0.018 * hs, 0.034 * hs, 4), padMat);
    const earAng = side > 0 ? Math.PI * 0.28 : Math.PI * 0.72;
    miniEar.position.set(Math.cos(earAng) * (bandRadius + 0.016 * hs), Math.sin(earAng) * (bandRadius + 0.016 * hs), 0);
    miniEar.rotation.z = earAng - Math.PI * 0.5;
    miniEar.rotation.y = Math.PI * 0.25;
    root.add(miniEar);
  }

  let popScale = 0.01;

  return {
    slot: 'head',
    group: anchor,
    isDynamicHeadphones: true,
    update(dt, tSec, ctx) {
      const target = ctx.headphonesVisible ? 1.0 : 0.0;
      popScale += (target - popScale) * Math.min(1, dt * 12);
      anchor.visible = popScale > 0.02;
      if (!anchor.visible) return;
      anchor.scale.setScalar(popScale);

      // Gentle rainbow pastel LED shift when music is playing
      if (ctx.systemMood === 'music') {
        const hue = (tSec * 0.18) % 1.0;
        glowRingMat.color.setHSL(hue, 0.85, 0.66);
      } else {
        glowRingMat.color.setHex(0x38BDF8);
      }
    }
  };
}

const ACCESSORY_BUILDERS = {
  rice_cooker: buildRiceCooker,
  whale_tail: buildWhaleTail,
  maid_headband: buildMaidHeadband,
  cat_ears: buildCatEars,
  cat_tail: buildCatTail,
  starlight: buildStarlightOrbit,
  red_scarf: buildRedScarf,
  sunflower_pin: buildSunflowerPin,
  dragon_horns: buildDragonHorns,
  dragon_wings: buildDragonWings,
  dragon_tail: buildDragonTail,
  headphones: buildHeadphones
};

// ============================================================================
// 3D AUTONOMOUS LIFE & STATE THEATER PROPS
// ============================================================================

function buildFloatingLaptop(s) {
  const root = new THREE.Group();
  const silverMat = makeToonMat(0xE2E8F0, { emissive: 0x94A3B8, emissiveIntensity: 0.22 });
  const darkKeyMat = makeToonMat(0x1E293B, { emissive: 0x0F172A, emissiveIntensity: 0.12 });
  const screenBgMat = makeGlowMat(0x0F172A, 0.96);
  const codeLineMats = [
    makeGlowMat(0x38BDF8, 0.95),
    makeGlowMat(0xA78BFA, 0.95),
    makeGlowMat(0x34D399, 0.95),
    makeGlowMat(0xF472B6, 0.95)
  ];

  const w = 0.23 * s;
  const d = 0.155 * s;
  const baseH = 0.010 * s;

  // Sleek aluminum base + keyboard deck
  const base = new THREE.Mesh(new THREE.BoxGeometry(w, baseH, d), silverMat);
  const kbDeck = new THREE.Mesh(new THREE.BoxGeometry(w * 0.86, baseH * 0.35, d * 0.56), darkKeyMat);
  kbDeck.position.set(0, baseH * 0.55, -d * 0.06);
  const trackpad = new THREE.Mesh(new THREE.BoxGeometry(w * 0.30, baseH * 0.25, d * 0.22), silverMat);
  trackpad.position.set(0, baseH * 0.54, d * 0.32);
  root.add(base, kbDeck, trackpad);

  // Hinged display lid (opens toward the character at -Z; character faces +Z so hinge is at +d/2!)
  const lidHinge = new THREE.Group();
  lidHinge.position.set(0, baseH * 0.5, d * 0.48);
  root.add(lidHinge);

  const lidShell = new THREE.Mesh(new THREE.BoxGeometry(w, d * 0.92, baseH * 0.72), silverMat);
  lidShell.position.set(0, d * 0.46, 0);
  lidHinge.add(lidShell);

  // Glowing outer pastel emblem dot (facing viewer!)
  const logo = new THREE.Mesh(new THREE.CircleGeometry(0.014 * s, 14), makeGlowMat(0xF8FAFC, 0.92));
  logo.position.set(0, d * 0.46, baseH * 0.40);
  lidHinge.add(logo);

  // Inner code screen facing the character (-Z)
  const screenPlane = new THREE.Mesh(new THREE.PlaneGeometry(w * 0.90, d * 0.80), screenBgMat);
  screenPlane.position.set(0, d * 0.46, -baseH * 0.38);
  screenPlane.rotation.y = Math.PI;
  lidHinge.add(screenPlane);

  const codeBars = [];
  for (let row = 0; row < 5; row++) {
    const bw = w * (0.32 + ((row * 17) % 35) * 0.012);
    const bar = new THREE.Mesh(
      new THREE.PlaneGeometry(bw, d * 0.065),
      codeLineMats[row % codeLineMats.length]
    );
    bar.position.set((w * 0.36) - bw * 0.5, d * (0.72 - row * 0.13), -baseH * 0.41);
    bar.rotation.y = Math.PI;
    lidHinge.add(bar);
    codeBars.push({ bar, baseW: bw });
  }

  return {
    group: root,
    update(dt, tSec, openProgress) {
      // Hinge opens smoothly from closed (-Math.PI*0.5) to ergonomic typing angle (+0.32 rad)
      lidHinge.rotation.x = -Math.PI * 0.48 + openProgress * (Math.PI * 0.48 + 0.30);
      root.position.y = Math.sin(tSec * 2.5) * 0.009 * s;
      root.rotation.y = Math.sin(tSec * 1.1) * 0.08;
      for (let i = 0; i < codeBars.length; i++) {
        const pulse = 0.65 + 0.35 * Math.abs(Math.sin(tSec * 4.5 + i * 1.1));
        codeBars[i].bar.scale.x = pulse;
      }
    }
  };
}

function buildLifePropMesh(kind, s) {
  const g = new THREE.Group();

  if (kind === 'boba') {
    const cupMat = makeToonMat(0xFDE68A, { transparent: true, opacity: 0.84, emissive: 0xF59E0B, emissiveIntensity: 0.18 });
    const lidMat = makeToonMat(0xFFFFFF, { transparent: true, opacity: 0.72 });
    const strawMat = makeToonMat(0xF472B6, { emissive: 0xEC4899, emissiveIntensity: 0.25 });
    const pearlMat = makeToonMat(0x2E1065);

    const cup = new THREE.Mesh(new THREE.CylinderGeometry(0.048 * s, 0.036 * s, 0.115 * s, 18), cupMat);
    const dome = new THREE.Mesh(new THREE.SphereGeometry(0.048 * s, 16, 10, 0, Math.PI * 2, 0, Math.PI * 0.5), lidMat);
    dome.position.y = 0.057 * s;
    const rim = new THREE.Mesh(new THREE.TorusGeometry(0.049 * s, 0.004 * s, 8, 20), lidMat);
    rim.rotation.x = Math.PI * 0.5;
    rim.position.y = 0.057 * s;
    const straw = new THREE.Mesh(new THREE.CylinderGeometry(0.007 * s, 0.007 * s, 0.16 * s, 10), strawMat);
    straw.position.set(0.008 * s, 0.038 * s, 0);
    straw.rotation.z = -0.18;
    g.add(cup, dome, rim, straw);

    for (let i = 0; i < 7; i++) {
      const a = (i / 7) * Math.PI * 2;
      const p = new THREE.Mesh(new THREE.SphereGeometry(0.0085 * s, 8, 8), pearlMat);
      p.position.set(Math.cos(a) * 0.018 * s, -0.042 * s + (i % 2) * 0.012 * s, Math.sin(a) * 0.018 * s);
      g.add(p);
    }
    return {
      group: g,
      update(dt, tSec) {
        g.rotation.z = Math.sin(tSec * 2.6) * 0.10;
        g.rotation.y = tSec * 0.65;
      }
    };
  }

  if (kind === 'ramen' || kind === 'steam') {
    const bowlMat = makeToonMat(0xE11D48, { emissive: 0x9F1239, emissiveIntensity: 0.20, doubleSide: true });
    const brothMat = makeToonMat(0xFBBF24, { emissive: 0xF59E0B, emissiveIntensity: 0.28 });
    const stickMat = makeToonMat(0xFDE68A);
    const eggMat = makeToonMat(0xFFFFFF);

    const bowl = new THREE.Mesh(new THREE.SphereGeometry(0.068 * s, 20, 12, 0, Math.PI * 2, Math.PI * 0.46, Math.PI * 0.54), bowlMat);
    const foot = new THREE.Mesh(new THREE.CylinderGeometry(0.032 * s, 0.034 * s, 0.014 * s, 16), bowlMat);
    foot.position.y = -0.066 * s;
    const broth = new THREE.Mesh(new THREE.CircleGeometry(0.063 * s, 18), brothMat);
    broth.rotation.x = -Math.PI * 0.5;
    broth.position.y = -0.004 * s;
    const egg = new THREE.Mesh(new THREE.SphereGeometry(0.018 * s, 12, 8), eggMat);
    egg.scale.y = 0.42;
    egg.position.set(0.022 * s, 0.001 * s, 0.014 * s);
    const yolk = new THREE.Mesh(new THREE.SphereGeometry(0.010 * s, 10, 8), makeToonMat(0xF97316));
    yolk.scale.y = 0.45;
    yolk.position.set(0.022 * s, 0.005 * s, 0.014 * s);

    const st1 = new THREE.Mesh(new THREE.CylinderGeometry(0.003 * s, 0.004 * s, 0.145 * s, 8), stickMat);
    st1.rotation.z = Math.PI * 0.43;
    st1.position.set(0.01 * s, 0.022 * s, -0.015 * s);
    const st2 = st1.clone();
    st2.rotation.z = Math.PI * 0.47;
    st2.position.z = -0.002 * s;

    const puffs = [];
    for (let i = 0; i < 3; i++) {
      const pm = makeGlowMat(0xFFFFFF, 0.45);
      const pf = new THREE.Mesh(new THREE.SphereGeometry(0.016 * s, 10, 8), pm);
      g.add(pf);
      puffs.push({ pf, pm, ph: i / 3 });
    }
    g.add(bowl, foot, broth, egg, yolk, st1, st2);

    return {
      group: g,
      update(dt, tSec) {
        g.rotation.y = Math.sin(tSec * 1.2) * 0.25;
        for (let i = 0; i < puffs.length; i++) {
          const p = puffs[i];
          p.ph = (p.ph + dt * 0.55) % 1;
          p.pf.position.set(Math.sin(tSec * 3 + i * 2) * 0.02 * s, (0.015 + p.ph * 0.11) * s, 0);
          p.pf.scale.setScalar(0.6 + p.ph * 0.9);
          p.pm.opacity = (1 - p.ph) * 0.48;
        }
      }
    };
  }

  if (kind === 'coffee') {
    const mugMat = makeToonMat(0xFFF7ED, { emissive: 0xFED7AA, emissiveIntensity: 0.22 });
    const coffeeMat = makeToonMat(0x78350F, { emissive: 0x451A03, emissiveIntensity: 0.15 });
    const mug = new THREE.Mesh(new THREE.CylinderGeometry(0.044 * s, 0.038 * s, 0.088 * s, 18), mugMat);
    const handle = new THREE.Mesh(new THREE.TorusGeometry(0.024 * s, 0.006 * s, 8, 16, Math.PI * 1.1), mugMat);
    handle.position.set(0.042 * s, 0, 0);
    handle.rotation.z = -Math.PI * 0.5;
    const top = new THREE.Mesh(new THREE.CircleGeometry(0.040 * s, 16), coffeeMat);
    top.rotation.x = -Math.PI * 0.5;
    top.position.y = 0.042 * s;

    const puffs = [];
    for (let i = 0; i < 3; i++) {
      const pm = makeGlowMat(0xFFFFFF, 0.44);
      const pf = new THREE.Mesh(new THREE.SphereGeometry(0.014 * s, 10, 8), pm);
      g.add(pf);
      puffs.push({ pf, pm, ph: i / 3 });
    }
    g.add(mug, handle, top);
    return {
      group: g,
      update(dt, tSec) {
        g.rotation.y = Math.sin(tSec * 1.1) * 0.35;
        for (let i = 0; i < puffs.length; i++) {
          const p = puffs[i];
          p.ph = (p.ph + dt * 0.5) % 1;
          p.pf.position.set(Math.sin(tSec * 2.6 + i) * 0.014 * s, (0.05 + p.ph * 0.095) * s, 0);
          p.pf.scale.setScalar(0.55 + p.ph * 0.8);
          p.pm.opacity = (1 - p.ph) * 0.44;
        }
      }
    };
  }

  if (kind === 'book') {
    const coverMat = makeToonMat(0x7C3AED, { emissive: 0x5B21B6, emissiveIntensity: 0.25 });
    const pageMat = makeToonMat(0xFFFBEB, { emissive: 0xFEF3C7, emissiveIntensity: 0.24 });
    const runeMat = makeGlowMat(0xFDE047, 0.95);

    const leftWing = new THREE.Group();
    const rightWing = new THREE.Group();
    const cL = new THREE.Mesh(new THREE.BoxGeometry(0.072 * s, 0.008 * s, 0.098 * s), coverMat);
    cL.position.x = -0.036 * s;
    const pL = new THREE.Mesh(new THREE.BoxGeometry(0.066 * s, 0.012 * s, 0.090 * s), pageMat);
    pL.position.set(-0.034 * s, 0.008 * s, 0);
    leftWing.add(cL, pL);

    const cR = cL.clone(); cR.position.x = 0.036 * s;
    const pR = pL.clone(); pR.position.x = 0.034 * s;
    rightWing.add(cR, pR);

    const rune = new THREE.Mesh(createStar3DGeometry(0.024 * s, 0.009 * s, 0.008 * s), runeMat);
    rune.position.y = 0.065 * s;

    g.add(leftWing, rightWing, rune);
    g.rotation.x = 0.38;

    return {
      group: g,
      update(dt, tSec) {
        const flap = 0.30 + Math.sin(tSec * 3.0) * 0.08;
        leftWing.rotation.z = flap;
        rightWing.rotation.z = -flap;
        rune.rotation.y = tSec * 2.4;
        rune.position.y = (0.062 + Math.sin(tSec * 3.5) * 0.014) * s;
      }
    };
  }

  if (kind === 'music') {
    const colors = [0xF472B6, 0x38BDF8, 0xFDE047];
    const notes = [];
    for (let i = 0; i < 3; i++) {
      const mat = makeToonMat(colors[i], { emissive: colors[i], emissiveIntensity: 0.38 });
      const n = new THREE.Group();
      const head = new THREE.Mesh(new THREE.SphereGeometry(0.018 * s, 12, 10), mat);
      head.scale.set(1.25, 0.88, 0.75);
      head.rotation.z = 0.32;
      const stem = new THREE.Mesh(new THREE.CylinderGeometry(0.004 * s, 0.004 * s, 0.064 * s, 8), mat);
      stem.position.set(0.016 * s, 0.030 * s, 0);
      const flag = new THREE.Mesh(new THREE.BoxGeometry(0.026 * s, 0.012 * s, 0.006 * s), mat);
      flag.position.set(0.026 * s, 0.056 * s, 0);
      flag.rotation.z = -0.36;
      n.add(head, stem, flag);
      g.add(n);
      notes.push(n);
    }
    return {
      group: g,
      update(dt, tSec) {
        for (let i = 0; i < notes.length; i++) {
          const a = tSec * 2.2 + (i * Math.PI * 2) / 3;
          notes[i].position.set(Math.cos(a) * 0.055 * s, Math.sin(tSec * 3.8 + i) * 0.035 * s + (i - 1) * 0.03 * s, Math.sin(a) * 0.035 * s);
          notes[i].rotation.z = Math.sin(tSec * 4.2 + i) * 0.22;
        }
      }
    };
  }

  if (kind === 'zzz') {
    const cloudMat = makeToonMat(0xF5F3FF, { emissive: 0xDDD6FE, emissiveIntensity: 0.32, transparent: true, opacity: 0.92 });
    const zMat = makeToonMat(0xC4B5FD, { emissive: 0xA78BFA, emissiveIntensity: 0.45 });

    const cloud = new THREE.Group();
    const puffs = [
      [0, 0, 0, 0.042],
      [-0.034, -0.006, 0.005, 0.030],
      [0.034, -0.005, -0.004, 0.032],
      [0.012, 0.018, 0.006, 0.028]
    ];
    for (const [px, py, pz, pr] of puffs) {
      const m = new THREE.Mesh(new THREE.SphereGeometry(pr * s, 14, 12), cloudMat);
      m.position.set(px * s, py * s, pz * s);
      cloud.add(m);
    }
    g.add(cloud);

    const zs = [];
    for (let i = 0; i < 3; i++) {
      const zm = create3DZLetter((0.026 + i * 0.009) * s, zMat);
      g.add(zm);
      zs.push({ mesh: zm, idx: i });
    }

    return {
      group: g,
      update(dt, tSec) {
        cloud.position.y = Math.sin(tSec * 1.6) * 0.010 * s;
        for (const z of zs) {
          const ph = ((tSec * 0.45 + z.idx * 0.33) % 1.0);
          z.mesh.position.set((0.015 + ph * 0.055) * s, (0.045 + ph * 0.13) * s, 0.015 * s);
          const sc = ph < 0.2 ? (ph / 0.2) : (1 - (ph - 0.2) * 0.45);
          z.mesh.scale.setScalar(Math.max(0.01, sc));
          z.mesh.rotation.z = Math.sin(tSec * 2.4 + z.idx) * 0.18;
        }
      }
    };
  }

  // Default: 'stars' (cluster of 3D shooting star crystals)
  const starGeo = createStar3DGeometry(0.036 * s, 0.013 * s, 0.012 * s);
  const cols = [0xFDE047, 0xF472B6, 0xC4B5FD, 0x38BDF8];
  const items = [];
  for (let i = 0; i < 4; i++) {
    const m = new THREE.Mesh(starGeo, makeToonMat(cols[i], { emissive: cols[i], emissiveIntensity: 0.48 }));
    g.add(m);
    items.push(m);
  }
  return {
    group: g,
    update(dt, tSec) {
      for (let i = 0; i < items.length; i++) {
        const a = tSec * 2.4 + i * 1.57;
        items[i].position.set(Math.cos(a) * 0.052 * s, Math.sin(a * 1.3) * 0.052 * s, Math.sin(a) * 0.03 * s);
        items[i].rotation.y = tSec * 2.8 + i;
        items[i].scale.setScalar(0.68 + Math.sin(tSec * 5 + i) * 0.25);
      }
    }
  };
}

function clampVal(v, lo, hi) {
  return v < lo ? lo : (v > hi ? hi : v);
}

// ============================================================================
// MASTER VRM 3D PROPS & ACCESSORIES MANAGER
// ============================================================================

export class VRMProps3DManager {
  constructor() {
    this.root = new THREE.Group();
    this.root.name = 'AGY_VRMProps3DRoot';

    this.vrm = null;
    this.isVrm0 = false;
    this.genericRig = null;
    this.metrics = {
      height: 1.55,
      unitScale: 1.0,
      headScale: 1.0,
      headPropScale: 1.0,
      crownOffset: 0.21
    };

    this.accessoryEntries = []; // [{ id, slot, anchorGroup, instance }]
    this.workFocusProp = null;
    this.workFocusAnchor = null;
    this.workFocusScale = 0;

    this.zzzProp = null;
    this.zzzAnchor = null;
    this.zzzScale = 0;

    this.activeLifeProp = null; // { kind, anchor, instance, scale, exiting }
    this.companionPropEntry = null; // { anchor, holder, steamPuffs, steamAlpha, baseX, baseY, baseZ, baseRotY, targetHeight }
  }

  attachToContainer(containerGroup) {
    if (containerGroup && this.root.parent !== containerGroup) {
      containerGroup.add(this.root);
    }
  }

  clearAll() {
    for (const entry of this.accessoryEntries) {
      this.root.remove(entry.anchorGroup);
      disposeObject3D(entry.anchorGroup);
    }
    this.accessoryEntries = [];

    if (this.workFocusAnchor) {
      this.root.remove(this.workFocusAnchor);
      disposeObject3D(this.workFocusAnchor);
      this.workFocusAnchor = null;
      this.workFocusProp = null;
      this.workFocusScale = 0;
    }

    if (this.zzzAnchor) {
      this.root.remove(this.zzzAnchor);
      disposeObject3D(this.zzzAnchor);
      this.zzzAnchor = null;
      this.zzzProp = null;
      this.zzzScale = 0;
    }

    if (this.activeLifeProp) {
      this.root.remove(this.activeLifeProp.anchor);
      disposeObject3D(this.activeLifeProp.anchor);
      this.activeLifeProp = null;
    }

    if (this.companionPropEntry) {
      this.root.remove(this.companionPropEntry.anchor);
      disposeObject3D(this.companionPropEntry.anchor);
      this.companionPropEntry = null;
    }
  }

  dispose() {
    this.clearAll();
    if (this.root.parent) {
      this.root.parent.remove(this.root);
    }
  }

  /**
   * Configures 3D accessories & persistent theater props for the newly loaded VRM or generic GLB/FBX.
   */
  configureForAvatar({ vrm, isVrm0 = false, genericRig = null, metrics = {}, accessories = [], hasCompanionProp = false } = {}) {
    this.clearAll();
    this.vrm = vrm || null;
    this.isVrm0 = !!isVrm0;
    this.genericRig = genericRig || null;

    const h = clampVal(Number(metrics.height) || 1.55, 0.65, 2.60);
    const unitScale = clampVal(h / 1.55, 0.52, 1.45);
    const headScale = clampVal(Number(metrics.headScale) || 1.0, 0.85, 1.45);
    const headPropScale = unitScale * Math.pow(headScale, 0.85);
    const crownOffset = clampVal(
      Number(metrics.crownOffset) || (0.21 * headPropScale),
      0.13 * headPropScale,
      0.34 * headPropScale
    );

    this.metrics = { height: h, unitScale, headScale, headPropScale, crownOffset };

    const requested = new Set(
      (Array.isArray(accessories) ? accessories : [])
        .map((a) => String(a || '').trim().toLowerCase())
        .filter(Boolean)
    );
    // When a 1:1 Hunyuan 3D companionProp (e.g. model/prop_rice_cooker.glb) is configured,
    // suppress the procedural rice_cooker fallback so they never overlap!
    if (hasCompanionProp) {
      requested.delete('rice_cooker');
    }
    // Always pre-mount dynamic `headphones` so connecting AirPods / playing music pops them on smoothly!
    const explicitlyHasHeadphones = requested.has('headphones');
    requested.add('headphones');

    for (const accId of requested) {
      const builder = ACCESSORY_BUILDERS[accId];
      if (!builder) continue;
      const built = builder(this.metrics);
      built.explicit = accId === 'headphones' ? explicitlyHasHeadphones : true;
      const anchorGroup = new THREE.Group();
      anchorGroup.name = `AGY_Acc_${accId}`;
      anchorGroup.add(built.group);
      if (accId === 'headphones' && !explicitlyHasHeadphones) {
        built.group.visible = false;
      }
      this.root.add(anchorGroup);
      this.accessoryEntries.push({
        id: accId,
        slot: built.slot,
        anchorGroup,
        instance: built
      });
    }

    // Pre-build subtle non-blocking upper-side 3D focus starlight (`working` state — never blocks belly or chest!)
    this.workFocusProp = buildLifePropMesh('stars', unitScale * 0.72);
    this.workFocusAnchor = new THREE.Group();
    this.workFocusAnchor.name = 'AGY_WorkingFocus3D';
    this.workFocusAnchor.visible = false;
    this.workFocusAnchor.add(this.workFocusProp.group);
    this.root.add(this.workFocusAnchor);
    this.workFocusScale = 0;

    // Pre-build 3D Dream Cloud + 3D Zzz (`sleeping` state)
    this.zzzProp = buildLifePropMesh('zzz', unitScale);
    this.zzzAnchor = new THREE.Group();
    this.zzzAnchor.name = 'AGY_SleepingZzz3D';
    this.zzzAnchor.visible = false;
    this.zzzAnchor.add(this.zzzProp.group);
    this.root.add(this.zzzAnchor);
    this.zzzScale = 0;
  }

  /**
   * Triggers a 3D autonomous-life floating theater prop (`boba`, `ramen`, `coffee`, `book`, `music`, `stars`, `zzz`).
   */
  showAutonomousProp(kind) {
    const cleanKind = String(kind || 'stars').toLowerCase();
    if (this.activeLifeProp) {
      this.root.remove(this.activeLifeProp.anchor);
      disposeObject3D(this.activeLifeProp.anchor);
      this.activeLifeProp = null;
    }
    const instance = buildLifePropMesh(cleanKind, this.metrics.unitScale);
    const anchor = new THREE.Group();
    anchor.name = `AGY_LifeProp_${cleanKind}`;
    anchor.scale.setScalar(0.01);
    anchor.add(instance.group);
    this.root.add(anchor);
    this.activeLifeProp = {
      kind: cleanKind,
      anchor,
      instance,
      scale: 0.01
    };
  }

  /**
   * Mounts an external 1:1 Hunyuan 3D companion prop (.glb / .fbx, e.g. dafeiyu's giant rice cooker)
   * grounded cleanly beside the character with 60fps rising 3D steam particles and walk bounce.
   */
  setCompanionProp(propObject, config = {}) {
    if (!propObject) return null;
    if (this.companionPropEntry) {
      this.root.remove(this.companionPropEntry.anchor);
      disposeObject3D(this.companionPropEntry.anchor);
      this.companionPropEntry = null;
    }

    // Remove procedural rice_cooker fallback if it was mounted before companionProp finished loading
    for (let i = this.accessoryEntries.length - 1; i >= 0; i--) {
      if (this.accessoryEntries[i].id === 'rice_cooker') {
        this.root.remove(this.accessoryEntries[i].anchorGroup);
        disposeObject3D(this.accessoryEntries[i].anchorGroup);
        this.accessoryEntries.splice(i, 1);
      }
    }

    const charHeight = this.metrics.height || 1.55;
    const unitScale = this.metrics.unitScale || 1.0;
    const cfg = (config && typeof config === 'object') ? config : {};

    propObject.updateMatrixWorld(true);
    const rawBox = new THREE.Box3().setFromObject(propObject);
    const rawSize = new THREE.Vector3(0.4, 0.4, 0.4);
    const rawCenter = new THREE.Vector3();
    if (!rawBox.isEmpty()) {
      rawBox.getSize(rawSize);
      rawBox.getCenter(rawCenter);
    }

    const heightRatio = (typeof cfg.scale === 'number' && cfg.scale > 0)
      ? cfg.scale
      : ((typeof cfg.heightRatio === 'number' && cfg.heightRatio > 0) ? cfg.heightRatio : 0.42);
    const targetHeight = charHeight * clampVal(heightRatio, 0.12, 1.15);
    const refSpan = Math.max(0.001, rawSize.y || Math.max(rawSize.x, rawSize.z));
    const normScale = targetHeight / refSpan;
    const propWidth = rawSize.x * normScale;

    const anchor = new THREE.Group();
    anchor.name = 'AGY_CompanionPropAnchor';

    const holder = new THREE.Group();
    holder.name = 'AGY_CompanionPropHolder';

    const modelOffsetGroup = new THREE.Group();
    modelOffsetGroup.scale.setScalar(normScale);
    const minY = !rawBox.isEmpty() ? rawBox.min.y : 0;
    modelOffsetGroup.position.set(-rawCenter.x * normScale, -minY * normScale, -rawCenter.z * normScale);
    modelOffsetGroup.add(propObject);
    holder.add(modelOffsetGroup);

    const baseX = typeof cfg.x === 'number'
      ? cfg.x
      : (typeof cfg.offsetX === 'number'
        ? cfg.offsetX
        : (Array.isArray(cfg.offset) && typeof cfg.offset[0] === 'number' ? cfg.offset[0] : 0.24 * unitScale));
    const baseY = typeof cfg.y === 'number'
      ? cfg.y
      : (typeof cfg.offsetY === 'number'
        ? cfg.offsetY
        : (Array.isArray(cfg.offset) && typeof cfg.offset[1] === 'number' ? cfg.offset[1] : 0));
    const baseZ = typeof cfg.z === 'number'
      ? cfg.z
      : (typeof cfg.offsetZ === 'number'
        ? cfg.offsetZ
        : (Array.isArray(cfg.offset) && typeof cfg.offset[2] === 'number' ? cfg.offset[2] : 0.36 * unitScale));
    const baseRotY = typeof cfg.rotationY === 'number' ? cfg.rotationY : -0.22;

    holder.position.set(baseX, baseY, baseZ);
    holder.rotation.y = baseRotY;
    anchor.add(holder);

    // Soft rising 3D steam puffs above the companion prop (active in idle / happy / speaking / working)
    const steamEnabled = cfg.steam !== false;
    const steamPuffs = [];
    if (steamEnabled) {
      const puffRadius = Math.max(0.022 * unitScale, targetHeight * 0.055);
      const puffGeo = new THREE.SphereGeometry(puffRadius, 12, 10);
      const baseSteamMat = makeGlowMat(0xF0F9FF, 0.44);
      for (let i = 0; i < 7; i++) {
        const pMat = baseSteamMat.clone();
        const puff = new THREE.Mesh(puffGeo, pMat);
        holder.add(puff);
        steamPuffs.push({ mesh: puff, mat: pMat, phase: i / 7 });
      }
    }

    this.root.add(anchor);
    this.companionPropEntry = {
      anchor,
      holder,
      steamPuffs,
      steamAlpha: 1.0,
      baseX,
      baseY,
      baseZ,
      baseRotY,
      targetHeight,
      propWidth
    };
    return {
      targetHeight,
      propWidth,
      baseX,
      baseZ,
      rightExtent: Math.abs(baseX) + propWidth * 0.55
    };
  }

  /**
   * Resolves a bone slot's standardized local position, quaternion, and worldScale compensation inside `this.root`.
   */
  syncBoneAnchor(slot, targetGroup) {
    this.root.updateWorldMatrix(true, false);
    this.root.getWorldScale(_v3Scale);
    // Compensate scale if parent container ever carries raw FBX cm/mm scale (e.g. 0.01 or 100.0)
    if (_v3Scale.y < 0.25 || _v3Scale.y > 4.0) {
      targetGroup.scale.set(
        1 / Math.max(1e-5, Math.abs(_v3Scale.x)),
        1 / Math.max(1e-5, Math.abs(_v3Scale.y)),
        1 / Math.max(1e-5, Math.abs(_v3Scale.z))
      );
    } else {
      targetGroup.scale.set(1, 1, 1);
    }

    if (slot === 'floor') {
      targetGroup.position.set(0, 0, 0);
      targetGroup.quaternion.identity();
      return;
    }
    _invMat.copy(this.root.matrixWorld).invert();

    if (this.vrm && this.vrm.humanoid) {
      const rawBone = this.vrm.humanoid.getRawBoneNode(slot)
        || (slot === 'upperChest' ? this.vrm.humanoid.getRawBoneNode('chest') : null)
        || (slot === 'chest' ? this.vrm.humanoid.getRawBoneNode('spine') : null);
      const normBone = this.vrm.humanoid.getNormalizedBoneNode(slot)
        || (slot === 'upperChest' ? this.vrm.humanoid.getNormalizedBoneNode('chest') : null)
        || (slot === 'chest' ? this.vrm.humanoid.getNormalizedBoneNode('spine') : null);

      if (rawBone && normBone) {
        rawBone.getWorldPosition(_v3A);
        _v3A.applyMatrix4(_invMat);
        targetGroup.position.copy(_v3A);

        this.root.getWorldQuaternion(_qA).invert();
        normBone.getWorldQuaternion(targetGroup.quaternion);
        if (this.isVrm0) {
          targetGroup.quaternion.multiply(_qRotY180);
        }
        targetGroup.quaternion.premultiply(_qA);
        return;
      }
    }

    // Generic .fbx / .glb humanoid rig bone tracking (with bind-pose world quaternion delta!)
    const bones = this.genericRig?.bones;
    let resolvedSlot = null;
    if (bones) {
      if (bones[slot]) resolvedSlot = slot;
      else if (slot === 'upperChest') resolvedSlot = bones.chest ? 'chest' : (bones.spine ? 'spine' : null);
      else if (slot === 'chest') resolvedSlot = bones.spine ? 'spine' : (bones.upperChest ? 'upperChest' : null);
      else if (slot === 'neck') resolvedSlot = bones.head ? 'head' : (bones.chest ? 'chest' : null);
    }
    const gb = resolvedSlot ? bones[resolvedSlot] : null;
    if (gb) {
      gb.getWorldPosition(_v3A);
      _v3A.applyMatrix4(_invMat);
      targetGroup.position.copy(_v3A);

      const restWQ = this.genericRig?.restWorldQuats?.[resolvedSlot];
      if (restWQ) {
        this.root.getWorldQuaternion(_qA).invert();
        gb.getWorldQuaternion(targetGroup.quaternion);
        targetGroup.quaternion.premultiply(_qA);
        _qRestInv.copy(restWQ).invert();
        targetGroup.quaternion.multiply(_qRestInv);
      } else {
        targetGroup.quaternion.identity();
      }

      // If upperChest fell back to low spine bone, shift anchor slightly upward along torso up-axis
      if (slot === 'upperChest' && resolvedSlot === 'spine') {
        _v3B.set(0, 0.11 * this.metrics.unitScale, 0).applyQuaternion(targetGroup.quaternion);
        targetGroup.position.add(_v3B);
      }
      return;
    }

    // Proportional height fallback for unrigged static meshes
    const h = this.metrics.height;
    const ratios = { head: 0.80, neck: 0.73, upperChest: 0.67, chest: 0.62, spine: 0.56, hips: 0.50 };
    targetGroup.position.set(0, h * (ratios[slot] ?? 0.60), 0);
    targetGroup.quaternion.identity();
  }

  /**
   * Main 60fps update called AFTER `vrm.update(dt)` and `scene.updateMatrixWorld()` so all raw bones are fresh.
   */
  update(dt, tSec, runtime = {}) {
    const state = runtime.state || 'idle';
    const systemMood = runtime.systemMood || 'normal';
    const peripherals = runtime.peripherals || {};
    const activeProp = runtime.activeProp || null;
    const s = this.metrics.unitScale;

    const ctx = {
      state,
      systemMood,
      isWalking: runtime.behavior === 'patrol',
      isAirborne: runtime.behavior === 'dragged' || runtime.behavior === 'falling',
      dragVx: runtime.dragVx || 0,
      headphonesVisible: false
    };

    // 1. Update bone-mounted character accessories
    for (const entry of this.accessoryEntries) {
      if (entry.id === 'headphones') {
        ctx.headphonesVisible = Boolean(
          entry.instance.explicit ||
          systemMood === 'music' ||
          peripherals.headphones
        );
      }
      this.syncBoneAnchor(entry.slot, entry.anchorGroup);
      entry.instance.update(dt, tSec, ctx);
    }

    // 1b. Update 1:1 Hunyuan 3D Companion Prop (e.g. dafeiyu's giant steaming rice cooker .glb)
    if (this.companionPropEntry) {
      const cp = this.companionPropEntry;
      this.syncBoneAnchor('floor', cp.anchor);
      const isHappy = state === 'happy';
      const walkBounce = ctx.isWalking ? Math.abs(Math.sin(tSec * 9.0)) * 0.045 * cp.targetHeight : 0;
      const happyHop = isHappy ? Math.abs(Math.sin(tSec * 6.4)) * 0.032 * cp.targetHeight : 0;
      const idleBob = Math.sin(tSec * 2.3) * 0.004 * cp.targetHeight;
      const airLift = ctx.isAirborne ? (0.14 * s + Math.sin(tSec * 3.8) * 0.015 * s) : 0;

      cp.holder.position.set(
        cp.baseX,
        cp.baseY + Math.max(0, idleBob) + walkBounce + happyHop + airLift,
        cp.baseZ
      );
      const walkRock = ctx.isWalking ? Math.sin(tSec * 9.0) * 0.065 : (isHappy ? Math.sin(tSec * 6.4) * 0.045 : Math.sin(tSec * 1.6) * 0.016);
      cp.holder.rotation.set(0, cp.baseRotY, walkRock);

      if (cp.steamPuffs.length > 0) {
        const wantSteam = (state === 'idle' || state === 'happy' || state === 'speaking' || state === 'working' || state === 'approval');
        const targetSteamAlpha = wantSteam ? (isHappy ? 1.18 : 1.0) : 0.15;
        cp.steamAlpha += (targetSteamAlpha - cp.steamAlpha) * Math.min(1, dt * 4.5);
        const hProp = cp.targetHeight;
        const speed = isHappy ? 0.58 : 0.42;

        for (let i = 0; i < cp.steamPuffs.length; i++) {
          const sp = cp.steamPuffs[i];
          sp.phase = (sp.phase + dt * speed) % 1.0;
          const p = sp.phase;
          const ang = i * 1.65 + tSec * 1.45;
          const spread = (0.04 + p * 0.09) * hProp;
          sp.mesh.position.set(
            Math.sin(ang) * spread,
            hProp * (0.86 + p * 0.46),
            Math.cos(ang * 0.85) * spread * 0.75
          );
          const sc = 0.52 + p * 1.22;
          sp.mesh.scale.set(sc, sc * 0.86, sc);
          const env = p < 0.22 ? (p / 0.22) : (1 - (p - 0.22) / 0.78);
          sp.mat.opacity = Math.max(0, Math.min(0.65, env * 0.45 * cp.steamAlpha));
          sp.mesh.visible = sp.mat.opacity > 0.01;
        }
      }
    }

    // 2. Update subtle upper-side 3D focus sparkles (`working` state — zero belly/chest obstruction)
    if (this.workFocusAnchor && this.workFocusProp) {
      const wantFocus = (state === 'working' && !ctx.isAirborne);
      const targetSc = wantFocus ? 1.0 : 0.0;
      this.workFocusScale += (targetSc - this.workFocusScale) * Math.min(1, dt * 9.5);
      this.workFocusAnchor.visible = this.workFocusScale > 0.015;
      if (this.workFocusAnchor.visible) {
        this.syncBoneAnchor('head', this.workFocusAnchor);
        this.workFocusAnchor.quaternion.identity();
        this.workFocusAnchor.position.x += 0.22 * s;
        this.workFocusAnchor.position.y += this.metrics.crownOffset * 0.52;
        this.workFocusAnchor.position.z += 0.05 * s;
        this.workFocusAnchor.scale.setScalar(this.workFocusScale);
        this.workFocusProp.update(dt, tSec);
      }
    }

    // 3. Update 3D Dream Cloud + Zzz (`sleeping` state)
    if (this.zzzAnchor && this.zzzProp) {
      const wantZzz = (state === 'sleeping' && !ctx.isAirborne);
      const targetZ = wantZzz ? 1.0 : 0.0;
      this.zzzScale += (targetZ - this.zzzScale) * Math.min(1, dt * 8.5);
      this.zzzAnchor.visible = this.zzzScale > 0.015;
      if (this.zzzAnchor.visible) {
        this.syncBoneAnchor('head', this.zzzAnchor);
        this.zzzAnchor.quaternion.identity();
        this.zzzAnchor.position.x += 0.16 * s;
        this.zzzAnchor.position.y += this.metrics.crownOffset * 0.78;
        this.zzzAnchor.position.z += 0.06 * s;
        this.zzzAnchor.scale.setScalar(this.zzzScale);
        this.zzzProp.update(dt, tSec);
      }
    }

    // 4. Update 3D Autonomous-Life Floating Theater Prop
    const wantLifeKind = (activeProp && state === 'idle' && !ctx.isWalking && !ctx.isAirborne)
      ? String(activeProp.kind || '').toLowerCase()
      : '';

    if (wantLifeKind && (!this.activeLifeProp || this.activeLifeProp.kind !== wantLifeKind)) {
      this.showAutonomousProp(wantLifeKind);
    }

    if (this.activeLifeProp) {
      const nowMs = performance.now();
      const nearEnd = activeProp ? (activeProp.durationMs - (nowMs - activeProp.startMs) < 480) : true;
      const targetLifeScale = (wantLifeKind && !nearEnd) ? 1.0 : 0.0;
      this.activeLifeProp.scale += (targetLifeScale - this.activeLifeProp.scale) * Math.min(1, dt * 10.0);

      if (this.activeLifeProp.scale <= 0.015 && targetLifeScale === 0) {
        this.root.remove(this.activeLifeProp.anchor);
        disposeObject3D(this.activeLifeProp.anchor);
        this.activeLifeProp = null;
      } else {
        const side = (activeProp && activeProp.side < 0) ? -1 : 1;
        this.syncBoneAnchor('chest', this.activeLifeProp.anchor);
        this.activeLifeProp.anchor.quaternion.identity();
        this.activeLifeProp.anchor.position.x += side * 0.22 * s;
        this.activeLifeProp.anchor.position.y += 0.08 * s + Math.sin(tSec * 2.5) * 0.014 * s;
        this.activeLifeProp.anchor.position.z += 0.14 * s;
        this.activeLifeProp.anchor.scale.setScalar(this.activeLifeProp.scale);
        this.activeLifeProp.instance.update(dt, tSec);
      }
    }
  }
}
