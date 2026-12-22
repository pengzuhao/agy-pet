(function() {
  window.createAgyPetLegacy3DEngine = function createAgyPetLegacy3DEngine(ctx) {
    const {
      vrmCanvas,
      contactShadow,
      flashEngineChip,
      resolvePackArchetype,
      spawnBurst,
      syncShadowVisibility
    } = ctx;

  // =========================================================================
  // ENGINE 2: DESKTOPMATE-GRADE 60FPS 3D VRM / GLB SKELETAL ANIMATION ENGINE
  // - Warm 3-Point Anime Studio Lighting + MToon Shadow Lift (zero muddy gray!)
  // - Auto-Framing (~84% window height, baseline-grounded for 1.1m chibi to 1.9m ojou & GLB)
  // - Full-State 60fps VRMA + BVH crossFadeTo (0.28-0.42s) + 10-18s Idle Micro-Variation
  // - 5-Vowel RMS Audio Lip-Sync (aa + cosine-modulated ih/ou/oh/ee)
  // - Smooth Eyeball (vrm.lookAt) + Post-Mixer Neck/Head Quaternion Slerp Gaze Tracking
  // - 3D Bone-Mounted Accessories & Autonomous Life 3D Theater Props (VRMProps3DManager)
  // =========================================================================
  const VRM_LIGHTING_PRESETS = {
    warm_anime: {
      keyColor: 0xFFF7EE, keyIntensity: 1.32,
      hemiSky: 0xFDF4FF, hemiGround: 0xBA9EC9, hemiIntensity: 0.96,
      ambColor: 0xFFF5F8, ambIntensity: 0.44,
      rimColor: 0xFCE7F3, rimIntensity: 0.88
    },
    soft_pastel: {
      keyColor: 0xFFF9F5, keyIntensity: 1.28,
      hemiSky: 0xF0F9FF, hemiGround: 0xD8B4FE, hemiIntensity: 1.02,
      ambColor: 0xFAF5FF, ambIntensity: 0.48,
      rimColor: 0xBAE6FD, rimIntensity: 0.92
    },
    cool_cel: {
      keyColor: 0xF8FAFC, keyIntensity: 1.30,
      hemiSky: 0xEEF2FF, hemiGround: 0xA5B4FC, hemiIntensity: 0.96,
      ambColor: 0xF5F3FF, ambIntensity: 0.45,
      rimColor: 0xE0E7FF, rimIntensity: 0.98
    }
  };

  const DEFAULT_3D_ANIM_POOLS = {
    idle: {
      ojou: ['bvh/neutral_idle.bvh', 'vrma/model_pose.vrma', 'vrma/lookaround.vrma', 'bvh/caring.bvh'],
      moe: ['bvh/neutral_idle.bvh', 'vrma/peace_sign.vrma', 'vrma/blush.vrma', 'vrma/lookaround.vrma'],
      genki: ['bvh/neutral_idle.bvh', 'vrma/motion_pose.vrma', 'vrma/hello.vrma', 'vrma/relax.vrma']
    },
    thinking: {
      default: ['vrma/thinking.vrma', 'bvh/curiosity.bvh']
    },
    working: {
      default: ['bvh/action_gaming.bvh', 'bvh/sit_idle3.bvh']
    },
    speaking: {
      ojou: ['vrma/greeting2.vrma', 'vrma/relax.vrma', 'bvh/caring.bvh'],
      moe: ['vrma/greeting2.vrma', 'bvh/caring.bvh', 'vrma/relax.vrma'],
      genki: ['vrma/greeting2.vrma', 'vrma/hello.vrma', 'bvh/caring.bvh']
    },
    happy: {
      ojou: ['vrma/clapping.vrma', 'vrma/greeting.vrma'],
      moe: ['vrma/peace_sign.vrma', 'vrma/spin.vrma'],
      genki: ['vrma/jump.vrma', 'bvh/dance_rumba.bvh']
    },
    jealous: {
      default: ['vrma/angry.vrma', 'bvh/annoyance.bvh']
    },
    error: {
      default: ['vrma/sad.vrma']
    },
    approval: {
      default: ['vrma/surprised.vrma', 'vrma/hello.vrma']
    },
    sleeping: {
      default: ['vrma/sleepy.vrma', 'bvh/sit_idle.bvh']
    },
    patrol: {
      ojou: ['bvh/action_walk.bvh'],
      moe: ['bvh/action_walk.bvh'],
      genki: ['bvh/action_walk.bvh', 'bvh/action_walk.bvh', 'bvh/action_jog.bvh']
    },
    dragged: {
      default: ['vrma/surprised.vrma', 'vrma/jump.vrma']
    },
    peek: {
      default: ['vrma/hello.vrma', 'vrma/greeting2.vrma']
    },
    pet: {
      default: ['bvh/hitarea_head.bvh', 'vrma/blush.vrma']
    },
    poke: {
      default: ['bvh/hitarea_chest.bvh', 'vrma/surprised.vrma']
    }
  };

  const ONE_SHOT_IDLE_GESTURES = new Set([
    'relax.vrma', 'peace_sign.vrma', 'blush.vrma', 'hello.vrma', 'lookaround.vrma',
    'model_pose.vrma', 'motion_pose.vrma', 'greeting.vrma', 'greeting2.vrma',
    'spin.vrma', 'show_full_body.vrma', 'shoot.vrma'
  ]);

  const vrmEngine = {
    libs: null,
    renderer: null,
    scene: null,
    camera: null,
    lights: null,
    lookAtTarget: null,
    avatarRoot: null,
    modelHolder: null,
    propsManager: null,

    vrm: null,
    gltfScene: null,
    gltfAnimations: [],
    genericRig: null,
    isGenericGlb: false,
    isFbxModel: false,
    isVrm0: false,
    modelKey: '',
    packId: '',
    manifest: null,
    archetype: 'moe',
    loadToken: 0,

    mixer: null,
    activeAction: null,
    activeAnimUrl: '',
    actionMap: new Map(),
    motionReqId: 0,
    oneShotTimer: null,
    idleVariationTimer: null,
    idlePoolIdx: 0,

    // Measured avatar metrics for auto-framing & contact shadow
    metrics: {
      height: 1.55,
      width: 0.55,
      headScale: 1.0,
      crownOffset: 0.21,
      restHipsWorldY: 0.85
    },

    // Expression & 5-vowel lip-sync state
    exprLookup: new Map(),
    emotionWeights: { happy: 0, angry: 0, sad: 0, surprised: 0, relaxed: 0 },
    emotionTargets: { happy: 0, angry: 0, sad: 0, surprised: 0, relaxed: 0 },
    reactionOverride: null, // { targets, untilSec }
    blinkTimer: 2.8,
    blinkProgress: 0,
    isBlinking: false,
    doubleBlinkPending: false,
    mouthOpen: 0,

    // Post-mixer neck/head gaze tracking quaternions
    preGazeNeckQuat: null,
    preGazeHeadQuat: null,
    hasPreGazeQuats: false,
    preGazeGenericNeckQuat: null,
    preGazeGenericHeadQuat: null,
    hasGenericPreGazeQuats: false,
    smoothNeckGazeQuat: null,
    smoothHeadGazeQuat: null,

    // 3D body yaw, drag inertia pendulum, landing cushion & shadow
    idleFacing: 1,
    oppositeGazeHoldSec: 0,
    lastIdleTurnAtSec: -10,
    currentBodyYaw: 0,
    targetBodyYaw: 0,
    bodyRoll: 0,
    bodyPitch: 0,
    pendulumAngle: 0,
    pendulumVel: 0,
    landingDipY: 0,
    landingDipVel: 0,
    proceduralPhase: 0,
    shadowScale: 1.0,
    shadowOpacity: 1.0,

    async ensureLibs() {
      if (this.libs) return this.libs;
      const v = `${ctx.currentBaseUrl}/packs/_vendor`;
      const [THREE, gltfMod, fbxMod, vrmMod, retargetMod, propsMod] = await Promise.all([
        import(`${v}/three.module.min.js`),
        import(`${v}/GLTFLoader.js`),
        import(`${v}/FBXLoader.js`),
        import(`${v}/three-vrm.module.min.js`),
        import(`${v}/vrm-bvh-retarget.js`),
        import(`${v}/vrm-props-3d.js`)
      ]);
      this.libs = {
        THREE,
        GLTFLoader: gltfMod.GLTFLoader,
        FBXLoader: fbxMod.FBXLoader,
        VRMLoaderPlugin: vrmMod.VRMLoaderPlugin,
        VRMUtils: vrmMod.VRMUtils,
        retarget: retargetMod,
        VRMProps3DManager: propsMod.VRMProps3DManager
      };
      this.preGazeNeckQuat = new THREE.Quaternion();
      this.preGazeHeadQuat = new THREE.Quaternion();
      this.preGazeGenericNeckQuat = new THREE.Quaternion();
      this.preGazeGenericHeadQuat = new THREE.Quaternion();
      this.smoothNeckGazeQuat = new THREE.Quaternion();
      this.smoothHeadGazeQuat = new THREE.Quaternion();
      return this.libs;
    },

    ensureStage() {
      const { THREE, VRMProps3DManager } = this.libs;
      if (this.renderer) return;

      this.renderer = new THREE.WebGLRenderer({
        canvas: vrmCanvas,
        alpha: true,
        antialias: true,
        powerPreference: 'high-performance'
      });
      this.renderer.setClearColor(0x000000, 0);
      this.renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2.0));
      this.renderer.outputColorSpace = THREE.SRGBColorSpace;
      this.renderer.toneMapping = THREE.NoToneMapping;

      this.scene = new THREE.Scene();

      // Warm 3-Point Anime Studio Lighting (Key + Rosy Hemisphere/Ambient Fill + Crisp Back Rim)
      const hemi = new THREE.HemisphereLight(0xFDF4FF, 0xBA9EC9, 0.96);
      hemi.position.set(0, 2.5, 0);
      const amb = new THREE.AmbientLight(0xFFF5F8, 0.44);
      const key = new THREE.DirectionalLight(0xFFF7EE, 1.32);
      key.position.set(1.35, 2.25, 2.85);
      const rim = new THREE.DirectionalLight(0xFCE7F3, 0.88);
      rim.position.set(-1.45, 2.10, -2.65);

      this.scene.add(hemi, amb, key, rim);
      this.lights = { hemi, amb, key, rim };

      this.camera = new THREE.PerspectiveCamera(26, 1, 0.05, 35);
      this.camera.position.set(0, 0.86, 3.35);
      this.camera.lookAt(0, 0.86, 0);

      this.lookAtTarget = new THREE.Object3D();
      this.lookAtTarget.position.set(0, 1.25, 2.6);
      this.scene.add(this.lookAtTarget);

      this.avatarRoot = new THREE.Group();
      this.avatarRoot.name = 'AGY_AvatarRoot';
      this.modelHolder = new THREE.Group();
      this.modelHolder.name = 'AGY_ModelHolder';
      this.avatarRoot.add(this.modelHolder);
      this.scene.add(this.avatarRoot);

      this.propsManager = new VRMProps3DManager();
      this.propsManager.attachToContainer(this.avatarRoot);

      this.resize();
    },

    applyLightingPreset(presetName, isGenericPbr = false) {
      if (!this.lights) return;
      const p = VRM_LIGHTING_PRESETS[presetName] || VRM_LIGHTING_PRESETS.warm_anime;
      this.lights.key.color.setHex(p.keyColor);
      this.lights.hemi.color.setHex(p.hemiSky);
      this.lights.amb.color.setHex(p.ambColor);
      this.lights.rim.color.setHex(p.rimColor);

      if (isGenericPbr) {
        // Three.js r169 MeshStandardMaterial divides punctual & ambient irradiance by PI (BRDF_Lambert).
        // Use soft frontal key light (never harsh top-down light!) + bright uniform hemisphere/ambient fill
        // so Hunyuan 3D anime & realistic characters render 100% vibrant and translucent with zero black/gray faces!
        this.lights.key.position.set(0.62, 0.96, 3.25);
        this.lights.key.intensity = 0.96;
        this.lights.hemi.groundColor.setHex(0xECE4F0);
        this.lights.hemi.intensity = 1.22;
        this.lights.amb.intensity = 0.68;
        this.lights.rim.position.set(-1.35, 1.85, -2.55);
        this.lights.rim.intensity = 0.58;
      } else {
        this.lights.key.position.set(1.35, 2.25, 2.85);
        this.lights.key.intensity = p.keyIntensity;
        this.lights.hemi.groundColor.setHex(p.hemiGround);
        this.lights.hemi.intensity = p.hemiIntensity;
        this.lights.amb.intensity = p.ambIntensity;
        this.lights.rim.position.set(-1.45, 2.10, -2.65);
        this.lights.rim.intensity = p.rimIntensity;
      }
    },

    unload() {
      this.loadToken++;
      this.motionReqId++;
      clearTimeout(this.oneShotTimer);
      this.oneShotTimer = null;
      clearTimeout(this.idleVariationTimer);
      this.idleVariationTimer = null;

      if (this.mixer) {
        this.mixer.stopAllAction();
        if (this.gltfScene) this.mixer.uncacheRoot(this.gltfScene);
        if (this.vrm?.scene) this.mixer.uncacheRoot(this.vrm.scene);
        this.mixer = null;
      }
      this.activeAction = null;
      this.activeAnimUrl = '';
      this.actionMap.clear();

      if (this.propsManager) {
        this.propsManager.clearAll();
      }

      const targetScene = this.vrm?.scene || this.gltfScene;
      if (targetScene && this.modelHolder) {
        this.modelHolder.remove(targetScene);
        if (this.libs?.VRMUtils && typeof this.libs.VRMUtils.deepDispose === 'function') {
          try { this.libs.VRMUtils.deepDispose(targetScene); } catch (e) {}
        }
      }
      this.vrm = null;
      this.gltfScene = null;
      this.gltfAnimations = [];
      this.genericRig = null;
      this.isGenericGlb = false;
      this.isFbxModel = false;
      this.hasPreGazeQuats = false;
      this.hasGenericPreGazeQuats = false;
      this._lastStaticBob = 0;
      this.exprLookup.clear();
    },

    resolvePackAssetUrl(relPath) {
      if (!relPath || typeof relPath !== 'string') return '';
      const trimmed = relPath.trim();
      if (!trimmed) return '';
      if (/^https?:\/\//i.test(trimmed)) return trimmed;
      if (trimmed.startsWith('/packs/')) return `${ctx.currentBaseUrl}${trimmed}`;
      if (trimmed.startsWith('packs/')) return `${ctx.currentBaseUrl}/${trimmed}`;
      return `${ctx.currentBaseUrl}/packs/${encodeURIComponent(this.packId)}/${encodeURI(trimmed)}`;
    },

    /**
     * Bridges high-fidelity PBR textures from `manifest.textureSource` (e.g. Hunyuan `model/mesh_pbr.glb`)
     * onto rigged `.fbx` / `.glb` SkinnedMeshes whose auto-rigger stripped embedded textures, handling
     * glTF (`flipY = false`) vs FBX OpenGL (`flipY = true`) UV conventions & WebGL2 ImageBitmap flipping.
     */
    async bridgeExternalPbrTextures(targetScene, manifest = {}, isFbx = false) {
      if (!targetScene || !this.libs) return;
      const { THREE, GLTFLoader } = this.libs;

      const hasValidMap = (mat) => Boolean(mat && mat.map && (mat.map.image || mat.map.source?.data));
      let anyMissingMap = false;
      let meshCount = 0;
      targetScene.traverse((obj) => {
        if (!obj.isMesh) return;
        meshCount++;
        const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
        if (mats.length === 0 || mats.some((m) => !hasValidMap(m))) {
          anyMissingMap = true;
        }
      });
      if (meshCount === 0) return;

      const explicitSource = String(manifest?.textureSource || '').trim();
      const shouldBridge = Boolean(explicitSource) || (isFbx && anyMissingMap);
      if (!shouldBridge) return;

      const sourceRel = explicitSource || 'model/mesh_pbr.glb';
      const sourceUrl = this.resolvePackAssetUrl(sourceRel);
      if (!sourceUrl) return;

      let texGltf = null;
      try {
        const gltfLoader = new GLTFLoader();
        gltfLoader.crossOrigin = 'anonymous';
        texGltf = await gltfLoader.loadAsync(sourceUrl);
      } catch (err) {
        if (explicitSource) {
          console.warn('[vrmEngine] textureSource load failed:', sourceUrl, err);
        }
        return;
      }
      if (!texGltf?.scene) return;

      const byName = new Map();
      let primarySrcMat = null;
      let bestVertCount = -1;
      const normKey = (s) => String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '');

      texGltf.scene.traverse((obj) => {
        if (!obj.isMesh || !obj.material) return;
        const vertCount = obj.geometry?.attributes?.position?.count || 0;
        const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
        for (const m of mats) {
          if (!hasValidMap(m)) continue;
          const kMesh = normKey(obj.name);
          const kMat = normKey(m.name);
          if (kMesh && !byName.has(kMesh)) byName.set(kMesh, m);
          if (kMat && !byName.has(kMat)) byName.set(kMat, m);
          if (vertCount > bestVertCount) {
            bestVertCount = vertCount;
            primarySrcMat = m;
          }
        }
      });

      if (!primarySrcMat) return;

      const wantFlipY = (typeof manifest?.flipTextureY === 'boolean')
        ? manifest.flipTextureY
        : Boolean(isFbx);

      const bridgedTexCache = new Map();
      const cloneTextureWithFlip = (srcTex, isColorMap) => {
        if (!srcTex) return null;
        const cacheKey = `${srcTex.uuid}::${wantFlipY ? 1 : 0}::${isColorMap ? 'srgb' : 'lin'}`;
        if (bridgedTexCache.has(cacheKey)) return bridgedTexCache.get(cacheKey);

        let img = srcTex.image || srcTex.source?.data;
        // WebGL2 ignores UNPACK_FLIP_Y_WEBGL when uploading an ImageBitmap; convert ImageBitmap to Canvas
        // when flipY differs so `tex.flipY = true` works 100% accurately in WKWebView / Safari / Chromium!
        if (img && typeof ImageBitmap !== 'undefined' && img instanceof ImageBitmap && Boolean(srcTex.flipY) !== wantFlipY) {
          const canvas = document.createElement('canvas');
          canvas.width = img.width || 1;
          canvas.height = img.height || 1;
          const ctx2d = canvas.getContext('2d');
          if (ctx2d) {
            ctx2d.drawImage(img, 0, 0);
            img = canvas;
          }
        }

        const cloned = srcTex.clone();
        if (img && img !== srcTex.image) {
          cloned.image = img;
        }
        cloned.flipY = wantFlipY;
        cloned.colorSpace = isColorMap ? THREE.SRGBColorSpace : THREE.NoColorSpace;
        cloned.wrapS = srcTex.wrapS;
        cloned.wrapT = srcTex.wrapT;
        cloned.needsUpdate = true;
        bridgedTexCache.set(cacheKey, cloned);
        return cloned;
      };

      const buildBridgedStandardMat = (oldMat, srcMat) => {
        const albedo = cloneTextureWithFlip(srcMat.map, true);
        const std = new THREE.MeshStandardMaterial({
          name: oldMat?.name || srcMat?.name || 'HunyuanBridgedPBR',
          color: new THREE.Color(0xffffff),
          map: albedo,
          normalMap: cloneTextureWithFlip(srcMat.normalMap, false),
          roughnessMap: cloneTextureWithFlip(srcMat.roughnessMap, false),
          metalnessMap: cloneTextureWithFlip(srcMat.metalnessMap, false),
          aoMap: cloneTextureWithFlip(srcMat.aoMap, false),
          emissiveMap: srcMat.emissiveMap ? cloneTextureWithFlip(srcMat.emissiveMap, true) : albedo,
          emissive: new THREE.Color(0xffffff),
          emissiveIntensity: 0.24,
          metalness: 0.04,
          roughness: 0.76,
          transparent: Boolean(srcMat.transparent || oldMat?.transparent),
          opacity: typeof srcMat.opacity === 'number' ? srcMat.opacity : (oldMat?.opacity ?? 1.0),
          alphaTest: Math.max(srcMat.alphaTest || 0, oldMat?.alphaTest || 0),
          side: srcMat.side ?? oldMat?.side ?? THREE.FrontSide
        });
        if (srcMat.normalScale && std.normalScale) {
          std.normalScale.copy(srcMat.normalScale);
        }
        std.needsUpdate = true;
        return std;
      };

      targetScene.traverse((obj) => {
        if (!obj.isMesh) return;
        const kMesh = normKey(obj.name);
        if (Array.isArray(obj.material)) {
          obj.material = obj.material.map((m) => {
            if (hasValidMap(m) && !explicitSource) return m;
            const matched = byName.get(normKey(m?.name)) || byName.get(kMesh) || primarySrcMat;
            return buildBridgedStandardMat(m, matched);
          });
        } else {
          const m = obj.material;
          if (!hasValidMap(m) || explicitSource) {
            const matched = byName.get(normKey(m?.name)) || byName.get(kMesh) || primarySrcMat;
            obj.material = buildBridgedStandardMat(m, matched);
          }
        }
      });
    },

    buildExpressionLookup(vrm) {
      this.exprLookup.clear();
      const map = vrm?.expressionManager?.expressionMap;
      if (!map) return;
      const keys = Object.keys(map);
      for (const k of keys) {
        this.exprLookup.set(k, k);
        this.exprLookup.set(k.toLowerCase(), k);
      }
      const aliases = {
        happy: ['happy', 'joy', 'fun', 'smile'],
        angry: ['angry', 'anger'],
        sad: ['sad', 'sorrow', 'grief'],
        surprised: ['surprised', 'surprise', 'shock'],
        relaxed: ['relaxed', 'fun', 'calm'],
        blink: ['blink', 'close'],
        aa: ['aa', 'a'],
        ih: ['ih', 'i'],
        ou: ['ou', 'u'],
        ee: ['ee', 'e'],
        oh: ['oh', 'o']
      };
      for (const [canonical, candidates] of Object.entries(aliases)) {
        if (this.exprLookup.has(canonical)) continue;
        for (const c of candidates) {
          const hit = this.exprLookup.get(c);
          if (hit) {
            this.exprLookup.set(canonical, hit);
            break;
          }
        }
      }
    },

    setExpressionSafe(name, weight) {
      const mgr = this.vrm?.expressionManager;
      if (!mgr || typeof mgr.setValue !== 'function') return;
      const targetName = this.exprLookup.get(name) || this.exprLookup.get(String(name).toLowerCase()) || name;
      try {
        mgr.setValue(targetName, Math.max(0, Math.min(1, weight)));
      } catch (e) {}
    },

    enhanceMaterialsAndCustomization(rootScene, customization = {}, { isGenericPbr = false } = {}) {
      const { THREE } = this.libs;
      const warmSkinLift = new THREE.Color(0xFFD9D4);
      const warmRimHint = new THREE.Color(0xFFF0F6);
      const hairTint = customization.hairTint ? new THREE.Color(customization.hairTint) : null;
      const eyeLeftTint = customization.eyeLeftTint ? new THREE.Color(customization.eyeLeftTint) : null;
      const eyeRightTint = customization.eyeRightTint ? new THREE.Color(customization.eyeRightTint) : null;

      // Upgrade legacy FBX Phong/Lambert materials to clean MeshStandardMaterial so PBR lighting is uniform & oil-free
      if (isGenericPbr) {
        const convertedMap = new Map();
        const convertLegacyMat = (m) => {
          if (!m) return m;
          if (m.isMToonMaterial || m.isMeshStandardMaterial || m.isMeshPhysicalMaterial || m.isMeshBasicMaterial || m.isMeshToonMaterial) {
            return m;
          }
          if (convertedMap.has(m)) return convertedMap.get(m);
          const std = new THREE.MeshStandardMaterial({
            name: m.name || '',
            color: m.map ? new THREE.Color(0xffffff) : (m.color ? m.color.clone() : new THREE.Color(0xffffff)),
            map: m.map || null,
            normalMap: m.normalMap || null,
            bumpMap: m.bumpMap || null,
            aoMap: m.aoMap || null,
            alphaMap: m.alphaMap || null,
            emissiveMap: m.emissiveMap || null,
            transparent: Boolean(m.transparent),
            opacity: typeof m.opacity === 'number' ? m.opacity : 1.0,
            alphaTest: m.alphaTest || 0,
            side: m.side ?? THREE.FrontSide,
            vertexColors: Boolean(m.vertexColors),
            depthWrite: m.depthWrite ?? true,
            metalness: 0.04,
            roughness: 0.76
          });
          convertedMap.set(m, std);
          return std;
        };

        rootScene.traverse((obj) => {
          if (!obj.isMesh || !obj.material) return;
          if (Array.isArray(obj.material)) {
            obj.material = obj.material.map(convertLegacyMat);
          } else {
            obj.material = convertLegacyMat(obj.material);
          }
        });
      }

      const visited = new Set();
      rootScene.traverse((obj) => {
        obj.frustumCulled = false;
        if (!obj.isMesh || !obj.material) return;
        const mats = Array.isArray(obj.material) ? obj.material : [obj.material];
        for (const mat of mats) {
          if (!mat || visited.has(mat)) continue;
          visited.add(mat);

          const mName = String(mat.name || obj.name || '');
          const isOutline = Boolean(mat.isOutline || /\(outline\)|outline/i.test(mName));
          if (isOutline) continue;

          const isSkinOrFace = /skin|face|body/i.test(mName) && !/eyeline|eyelash|brow|mouth/i.test(mName);
          const isHair = /hair/i.test(mName);
          const isEyeIris = /(eyeiris|iris|_eye)/i.test(mName) && !/(eyewhite|highlight|lash|line|brow)/i.test(mName);

          if (mat.map) {
            mat.map.colorSpace = THREE.SRGBColorSpace;
            mat.map.needsUpdate = true;
          }

          // 1. MToon material gentle brightening & anti-dead-black shadow lift
          const u = mat.uniforms;
          if (mat.isMToonMaterial || (u && u.shadeColorFactor)) {
            if (u?.giEqualizationFactor && typeof u.giEqualizationFactor.value === 'number') {
              u.giEqualizationFactor.value = Math.max(u.giEqualizationFactor.value, 0.78);
            } else if (typeof mat.giEqualizationFactor === 'number') {
              mat.giEqualizationFactor = Math.max(mat.giEqualizationFactor, 0.78);
            }

            if (u?.shadingToonyFactor && typeof u.shadingToonyFactor.value === 'number') {
              u.shadingToonyFactor.value = Math.max(u.shadingToonyFactor.value, 0.86);
            }

            const litCol = u?.litFactor?.value || mat.color;
            const shadeCol = u?.shadeColorFactor?.value || mat.shadeColorFactor;
            if (litCol && shadeCol && shadeCol.isColor) {
              if (isSkinOrFace) {
                // Warm peachy cel shadow on anime face/skin instead of muddy gray!
                const targetShade = litCol.clone().multiply(warmSkinLift);
                shadeCol.lerp(targetShade, 0.52);
              } else {
                const litLum = litCol.r * 0.299 + litCol.g * 0.587 + litCol.b * 0.114;
                const shLum = shadeCol.r * 0.299 + shadeCol.g * 0.587 + shadeCol.b * 0.114;
                if (litLum > 0.08 && shLum < litLum * 0.56) {
                  shadeCol.lerp(litCol.clone().multiplyScalar(0.74), 0.48);
                }
              }
            }

            // Subtle translucent anime rim sheen
            const rimCol = u?.parametricRimColorFactor?.value || mat.parametricRimColorFactor;
            if (rimCol && rimCol.isColor) {
              const rimLum = rimCol.r + rimCol.g + rimCol.b;
              if (rimLum < 0.08) {
                rimCol.copy(warmRimHint).multiplyScalar(0.16);
              }
              if (u?.parametricRimFresnelPowerFactor) {
                u.parametricRimFresnelPowerFactor.value = Math.max(2.8, u.parametricRimFresnelPowerFactor.value || 3.4);
              }
            }
          } else if (mat.isMeshStandardMaterial || mat.isMeshPhysicalMaterial) {
            // 2. Hunyuan 3D / Generic PBR (.glb / .fbx) true-to-illustration vibrant color safeguard:
            //    Clamp metalness <= 0.08 (eliminates dark metallic reflections without HDRI envMap),
            //    clamp roughness to 0.68 ~ 0.85 (eliminates oily plastic shine), and apply gentle
            //    texture-proportional emissive lift so 2D illustration colors stay 100% bright & crisp!
            const rawMetal = typeof mat.metalness === 'number' ? mat.metalness : 0.04;
            mat.metalness = Math.min(0.06, Math.max(0.0, rawMetal));

            const rawRough = typeof mat.roughness === 'number' ? mat.roughness : 0.76;
            mat.roughness = Math.min(0.85, Math.max(0.68, rawRough));

            if (mat.map) {
              // Prevent dimmed FBX diffuse factor (e.g. 0.8 gray) from darkening baked illustration textures
              if (mat.color && isGenericPbr) {
                const cLum = mat.color.r * 0.299 + mat.color.g * 0.587 + mat.color.b * 0.114;
                if (cLum > 0.45 && cLum < 0.98 && Math.abs(mat.color.r - mat.color.g) < 0.05 && Math.abs(mat.color.g - mat.color.b) < 0.05) {
                  mat.color.setHex(0xffffff);
                }
              }
              if (!mat.emissiveMap) {
                mat.emissiveMap = mat.map;
                mat.emissive.setHex(0xffffff);
                mat.emissiveIntensity = 0.24;
              } else {
                mat.emissiveMap.colorSpace = THREE.SRGBColorSpace;
                if ((mat.emissive.r + mat.emissive.g + mat.emissive.b) < 0.05) {
                  mat.emissive.setHex(0xffffff);
                  mat.emissiveIntensity = Math.max(0.22, mat.emissiveIntensity || 0.24);
                }
              }
            } else if (mat.color && mat.emissive) {
              const emLum = mat.emissive.r + mat.emissive.g + mat.emissive.b;
              if (emLum < 0.03) {
                mat.emissive.copy(mat.color).multiplyScalar(0.16);
              }
            }
          }

          // 3. Optional pack.customization tints (hairTint / eyeLeftTint / eyeRightTint)
          const targetCol = u?.litFactor?.value || mat.color;
          const targetShade = u?.shadeColorFactor?.value || mat.shadeColorFactor;
          if (isHair && hairTint && targetCol?.isColor) {
            targetCol.lerp(hairTint, 0.55);
            if (targetShade?.isColor) targetShade.lerp(hairTint.clone().multiplyScalar(0.68), 0.50);
          } else if (isEyeIris && (eyeLeftTint || eyeRightTint) && targetCol?.isColor) {
            const isRight = /right|_r\b|\.r\b/i.test(mName);
            const isLeft = /left|_l\b|\.l\b/i.test(mName);
            let chosenTint = eyeLeftTint || eyeRightTint;
            if (isRight && eyeRightTint) chosenTint = eyeRightTint;
            else if (isLeft && eyeLeftTint) chosenTint = eyeLeftTint;
            else if (eyeLeftTint && eyeRightTint && !isLeft && !isRight) {
              chosenTint = eyeLeftTint.clone().lerp(eyeRightTint, 0.5);
            }
            if (chosenTint) {
              targetCol.lerp(chosenTint, 0.58);
              if (targetShade?.isColor) targetShade.lerp(chosenTint.clone().multiplyScalar(0.72), 0.50);
            }
          }

          mat.needsUpdate = true;
        }
      });
    },

    applyProportionPreset(customization = {}) {
      // 1:1 generic .glb / .fbx character meshes already carry authentic artwork proportions;
      // scaling only the Head bone on a continuous SkinnedMesh would tear upper vs lower body!
      if (this.isGenericGlb) return 1.0;
      const preset = String(customization.proportionPreset || 'standard').toLowerCase();
      let headScale = 1.0;
      if (preset === 'chibi') headScale = 1.22;
      else if (preset === 'moe') headScale = 1.07;
      else if (preset === 'tall_queen') headScale = 0.96;

      if (Math.abs(headScale - 1.0) > 0.005) {
        if (this.vrm?.humanoid) {
          const rawHead = this.vrm.humanoid.getRawBoneNode('head');
          const normHead = this.vrm.humanoid.getNormalizedBoneNode('head');
          if (rawHead) rawHead.scale.setScalar(headScale);
          if (normHead) normHead.scale.setScalar(headScale);
        } else if (this.genericRig?.bones?.head) {
          this.genericRig.bones.head.scale.multiplyScalar(headScale);
        }
      }
      return headScale;
    },

    autoFrameAvatar(headScale = 1.0) {
      const { THREE } = this.libs;
      const rootScene = this.vrm?.scene || this.gltfScene;
      if (!rootScene || !this.camera || !this.modelHolder) return;

      this.modelHolder.position.set(0, 0, 0);
      this.modelHolder.scale.setScalar(1);
      this.avatarRoot.position.set(0, 0, 0);
      this.avatarRoot.rotation.set(0, 0, 0);
      this.avatarRoot.updateMatrixWorld(true);

      // Compute visible mesh bounding box (including live SkinnedMesh deformation in r169!)
      const meshBox = new THREE.Box3();
      const tmpBox = new THREE.Box3();
      let hasMeshBounds = false;
      rootScene.traverse((obj) => {
        if (!obj.isMesh || !obj.visible) return;
        if (/collider|hitbox|helper/i.test(obj.name || '')) return;
        try {
          if (obj.isSkinnedMesh && typeof obj.computeBoundingBox === 'function') {
            obj.computeBoundingBox();
            if (obj.boundingBox && !obj.boundingBox.isEmpty()) {
              tmpBox.copy(obj.boundingBox).applyMatrix4(obj.matrixWorld);
            } else {
              tmpBox.setFromObject(obj);
            }
          } else {
            tmpBox.setFromObject(obj);
          }
          const spanY = tmpBox.max.y - tmpBox.min.y;
          if (Number.isFinite(spanY) && spanY > 0.0005 && spanY < 100000) {
            meshBox.union(tmpBox);
            hasMeshBounds = true;
          }
        } catch (e) {}
      });

      // Normalize non-meter generic FBX / GLBs (e.g. cm-exported FBX at height ~160 or mm ~1600) into ~1.55m meter space
      if (this.isGenericGlb && hasMeshBounds) {
        const rawSpanY = meshBox.max.y - meshBox.min.y;
        if (rawSpanY > 3.2 || rawSpanY < 0.35) {
          const normScale = 1.55 / Math.max(0.001, rawSpanY);
          this.modelHolder.scale.setScalar(normScale);
          this.avatarRoot.updateMatrixWorld(true);
          meshBox.min.multiplyScalar(normScale);
          meshBox.max.multiplyScalar(normScale);
        }
      }

      // Measure exact humanoid bone positions (head crown -> leftFoot/rightFoot soles)
      const _p = new THREE.Vector3();
      const getBonePos = (slot) => {
        const b = this.vrm?.humanoid?.getRawBoneNode(slot) || this.genericRig?.bones?.[slot];
        if (!b) return null;
        b.getWorldPosition(_p);
        return _p.clone();
      };

      const headPos = getBonePos('head');
      const hipsPos = getBonePos('hips');
      const lFoot = getBonePos('leftFoot');
      const rFoot = getBonePos('rightFoot');
      const lToes = getBonePos('leftToes');
      const rToes = getBonePos('rightToes');

      const footCandidates = [lFoot?.y, rFoot?.y, lToes?.y, rToes?.y].filter((v) => typeof v === 'number' && Number.isFinite(v));
      let footBottomY = hasMeshBounds ? meshBox.min.y : 0;
      if (footCandidates.length > 0) {
        const minFootBoneY = Math.min(...footCandidates);
        const legEst = (hipsPos && hipsPos.y > minFootBoneY) ? (hipsPos.y - minFootBoneY) : 0.72;
        const soleEst = minFootBoneY - legEst * 0.055;
        footBottomY = hasMeshBounds
          ? ((Math.abs(meshBox.min.y - soleEst) < 0.18) ? Math.min(meshBox.min.y, soleEst) : soleEst)
          : soleEst;
      }

      let crownOffset = 0.21 * headScale;
      let headTopY = hasMeshBounds ? meshBox.max.y : 1.55;
      if (headPos) {
        if (hasMeshBounds && meshBox.max.y > headPos.y + 0.06 && meshBox.max.y < headPos.y + 0.85) {
          crownOffset = meshBox.max.y - headPos.y;
        } else {
          crownOffset = 0.21 * headScale;
        }
        crownOffset = Math.max(0.15 * headScale, Math.min(0.75 * headScale, crownOffset));
        headTopY = hasMeshBounds ? Math.max(meshBox.max.y, headPos.y + crownOffset) : (headPos.y + crownOffset);
      }

      // Reserve gentle top clearance if tall head accessories (cat_ears, dragon_horns, maid_headband) are active
      const accs = (this.manifest?.customization?.accessories || []).map((a) => String(a).toLowerCase());
      const hasTallHeadAcc = accs.some((a) => a === 'cat_ears' || a === 'dragon_horns' || a === 'maid_headband');
      const accExtraTop = hasTallHeadAcc ? (0.055 * headScale) : 0.0;

      // Ground soles cleanly onto y = 0.000 and center X/Z
      const centerX = hasMeshBounds ? ((meshBox.min.x + meshBox.max.x) * 0.5) : (hipsPos ? hipsPos.x : 0);
      const centerZ = hipsPos ? hipsPos.z : (hasMeshBounds ? ((meshBox.min.z + meshBox.max.z) * 0.5) : 0);
      this.modelHolder.position.set(-centerX, -footBottomY, -centerZ);
      this.avatarRoot.updateMatrixWorld(true);

      const charHeight = Math.max(0.55, (headTopY - footBottomY) + accExtraTop);
      const charWidth = hasMeshBounds ? Math.max(0.35, meshBox.max.x - meshBox.min.x) : (charHeight * 0.38);
      const restHipsWorldY = hipsPos ? Math.max(0.20, hipsPos.y - footBottomY) : (charHeight * 0.53);

      this.metrics = {
        height: charHeight,
        width: charWidth,
        headScale,
        crownOffset,
        restHipsWorldY,
        companionCenterX: 0
      };

      this.updateCameraFraming();
    },

    updateCameraFraming() {
      if (!this.camera) return;
      const framing = this.manifest?.framing || {};
      const fovDeg = (typeof framing.fov === 'number' && framing.fov >= 14 && framing.fov <= 60) ? framing.fov : 26;
      const framingScale = Math.max(0.55, Math.min(1.85, Number(framing.scale) || 1.0));
      const offsetY = Number(framing.offsetY) || 0;

      const charHeight = this.metrics.height || 1.55;
      const charWidth = this.metrics.width || 0.55;
      const aspect = this.camera.aspect || 1.0;

      // Target ~84% window height occupation, standing firmly on the 5.5% bottom baseline (#contact-shadow)!
      let visibleSpanY = (charHeight / 0.84) / framingScale;
      const minSpanForWidth = (charWidth * 1.24) / Math.max(0.45, aspect) / framingScale;
      if (minSpanForWidth > visibleSpanY) {
        visibleSpanY = minSpanForWidth;
      }

      const halfTan = Math.tan((fovDeg * Math.PI) / 360);
      const computedCamZ = (visibleSpanY * 0.5) / Math.max(0.05, halfTan);
      const cameraZ = (typeof framing.cameraZ === 'number' && framing.cameraZ > 0.4)
        ? framing.cameraZ
        : computedCamZ;

      const computedLookAtY = visibleSpanY * 0.445 - offsetY * charHeight;
      const lookAtY = (typeof framing.lookAtY === 'number')
        ? framing.lookAtY
        : computedLookAtY;

      const lookAtX = Number(this.metrics.companionCenterX) || 0;
      this.camera.fov = fovDeg;
      this.camera.position.set(lookAtX, lookAtY, cameraZ);
      this.camera.lookAt(lookAtX, lookAtY, 0);
      this.camera.updateProjectionMatrix();

      if (this.lookAtTarget) {
        this.lookAtTarget.position.set(0, charHeight * 0.78, cameraZ * 0.85);
      }
    },

    resolveAnimationUrl(entry) {
      if (!entry || typeof entry !== 'string') return '';
      const trimmed = entry.trim();
      if (!trimmed) return '';
      if (/^https?:\/\//i.test(trimmed)) return trimmed;
      if (trimmed.startsWith('/packs/')) return `${ctx.currentBaseUrl}${trimmed}`;
      if (trimmed.startsWith('packs/')) return `${ctx.currentBaseUrl}/${trimmed}`;
      if (trimmed.startsWith('_animations/')) return `${ctx.currentBaseUrl}/packs/${trimmed}`;
      if (trimmed.startsWith('vrma/') || trimmed.startsWith('bvh/')) {
        return `${ctx.currentBaseUrl}/packs/_animations/${trimmed}`;
      }
      return `${ctx.currentBaseUrl}/packs/${encodeURIComponent(this.packId)}/${encodeURI(trimmed)}`;
    },

    getAnimationPool(slotKey) {
      const customAnims = this.manifest?.animations;
      if (customAnims && typeof customAnims === 'object') {
        const aliasCandidates = {
          patrol: ['patrol', 'walk', 'run'],
          walk: ['walk', 'patrol'],
          error: ['error', 'sad', 'hurt'],
          jealous: ['jealous', 'angry'],
          happy: ['happy', 'jump', 'cheer', 'dance'],
          approval: ['approval', 'surprised', 'wave', 'hello'],
          dragged: ['dragged', 'jump', 'fall'],
          pet: ['pet', 'happy'],
          poke: ['poke', 'jump', 'surprised', 'angry', 'sad'],
          peek: ['peek', 'hello', 'happy', 'idle']
        };
        const keysToTry = aliasCandidates[slotKey] || [slotKey];
        for (const k of keysToTry) {
          const customList = customAnims[k];
          if (Array.isArray(customList) && customList.length > 0) {
            return customList.map((u) => this.resolveAnimationUrl(u)).filter(Boolean);
          } else if (typeof customList === 'string' && customList.trim()) {
            return [this.resolveAnimationUrl(customList)];
          }
        }
      }
      const group = DEFAULT_3D_ANIM_POOLS[slotKey] || DEFAULT_3D_ANIM_POOLS.idle;
      const list = group[this.archetype] || group.default || DEFAULT_3D_ANIM_POOLS.idle.moe;
      return list.map((u) => this.resolveAnimationUrl(u)).filter(Boolean);
    },

    async playAnimationUrl(url, { fadeSec = 0.32, loop = true, timeScale = 1.0, slotHint = '', onFinished = null } = {}) {
      if (!this.mixer) return false;
      const reqId = ++this.motionReqId;
      clearTimeout(this.oneShotTimer);
      this.oneShotTimer = null;

      const { THREE, retarget } = this.libs;

      // Generic .fbx / .glb mode: load external .fbx/.glb/.bvh/.vrma clip or embedded clip with 0.32s crossFadeTo!
      if (this.isGenericGlb) {
        let clip = null;
        let actionKey = '';
        const isResolvableUrl = typeof url === 'string' && /\.(fbx|glb|gltf|bvh|vrma)(\?.*)?$/i.test(url);
        if (isResolvableUrl) {
          try {
            clip = await retarget.loadExternalClipForGenericModel(url, this.gltfScene, this.genericRig, {
              modelKey: this.modelKey,
              slotHint: slotHint || ctx.currentState
            });
            if (clip) actionKey = url;
          } catch (err) {
            console.warn('[vrmEngine] generic external clip fallback:', url, err);
          }
        }
        if (reqId !== this.motionReqId || !this.mixer) return false;

        if (!clip && this.gltfAnimations.length > 0) {
          clip = retarget.pickEmbeddedGlbClip(this.gltfAnimations, slotHint || url || ctx.currentState);
          if (clip) actionKey = `embedded::${clip.name || clip.uuid}`;
        }

        if (!clip) {
          // Graceful fallback to 60fps procedural breathing + sway + gaze when no clip exists for this state
          if (this.activeAction) {
            this.activeAction.fadeOut(fadeSec);
            this.activeAction = null;
            this.activeAnimUrl = '';
          }
          return false;
        }

        let nextAction = this.actionMap.get(actionKey);
        if (!nextAction) {
          nextAction = this.mixer.clipAction(clip);
          this.actionMap.set(actionKey, nextAction);
        }

        if (this.activeAction === nextAction && loop) {
          nextAction.setEffectiveTimeScale(timeScale);
          return true;
        }

        nextAction.enabled = true;
        nextAction.setLoop(loop ? THREE.LoopRepeat : THREE.LoopOnce, loop ? Infinity : 1);
        nextAction.clampWhenFinished = !loop;
        nextAction.setEffectiveTimeScale(timeScale);
        nextAction.setEffectiveWeight(1);

        if (this.activeAction && this.activeAction !== nextAction) {
          nextAction.reset().play();
          this.activeAction.crossFadeTo(nextAction, fadeSec, false);
        } else {
          nextAction.reset().fadeIn(fadeSec).play();
        }

        this.activeAction = nextAction;
        this.activeAnimUrl = actionKey;

        if (!loop && typeof onFinished === 'function' && clip.duration > 0) {
          const waitMs = Math.max(250, (clip.duration / Math.max(0.25, timeScale) - fadeSec) * 1000);
          this.oneShotTimer = setTimeout(() => {
            if (reqId === this.motionReqId) onFinished();
          }, waitMs);
        }
        return true;
      }

      if (!url || !this.vrm) return false;

      let clip = null;
      try {
        clip = await retarget.loadRetargetedClip({
          url,
          vrm: this.vrm,
          modelKey: this.modelKey
        });
      } catch (err) {
        console.warn('[vrmEngine] animation load fallback:', url, err);
        return false;
      }

      if (reqId !== this.motionReqId || !clip || !this.mixer) return false;

      let nextAction = this.actionMap.get(url);
      if (!nextAction) {
        nextAction = this.mixer.clipAction(clip);
        this.actionMap.set(url, nextAction);
      }

      if (this.activeAction === nextAction && loop) {
        nextAction.setEffectiveTimeScale(timeScale);
        return true;
      }

      nextAction.enabled = true;
      nextAction.setLoop(loop ? THREE.LoopRepeat : THREE.LoopOnce, loop ? Infinity : 1);
      nextAction.clampWhenFinished = !loop;
      nextAction.setEffectiveTimeScale(timeScale);
      nextAction.setEffectiveWeight(1);

      if (this.activeAction && this.activeAction !== nextAction) {
        nextAction.reset().play();
        this.activeAction.crossFadeTo(nextAction, fadeSec, false);
      } else {
        nextAction.reset().fadeIn(fadeSec).play();
      }

      this.activeAction = nextAction;
      this.activeAnimUrl = url;

      if (!loop && typeof onFinished === 'function' && clip.duration > 0) {
        const waitMs = Math.max(250, (clip.duration / Math.max(0.25, timeScale) - fadeSec) * 1000);
        this.oneShotTimer = setTimeout(() => {
          if (reqId === this.motionReqId) onFinished();
        }, waitMs);
      }
      return true;
    },

    scheduleNextIdleVariation(isInitial = false) {
      clearTimeout(this.idleVariationTimer);
      this.idleVariationTimer = null;
      if (ctx.activeEngine !== 'vrm' || ctx.currentState !== 'idle' || ctx.currentBehavior !== 'none') return;

      const baseDelay = ctx.chatterLevel === 'lively' ? 15000 : (ctx.chatterLevel === 'quiet' ? 42000 : 24000);
      const span = ctx.chatterLevel === 'lively' ? 8000 : 14000;
      const delayMs = isInitial
        ? (10000 + Math.random() * 6000)
        : (baseDelay + Math.random() * span);

      this.idleVariationTimer = setTimeout(() => {
        if (ctx.activeEngine !== 'vrm' || ctx.currentState !== 'idle' || ctx.currentBehavior !== 'none' || ctx.isDragging || ctx.speechActive || !ctx.autonomousLifeEnabled) {
          this.scheduleNextIdleVariation(false);
          return;
        }
        // Pick organically from the character's bespoke dailyIdlePool (e.g. dafeiyu eat_nom, doubao drool_wipe, doujie hip_sway, claude read_page, gpt wing_hover)
        const dailyPool = (this.manifest && Array.isArray(this.manifest.dailyIdlePool) && this.manifest.dailyIdlePool.length > 0)
          ? this.manifest.dailyIdlePool
          : this.getAnimationPool('idle').slice(1);
        const coreIdlePool = this.getAnimationPool('idle');
        if (!dailyPool.length) {
          this.scheduleNextIdleVariation(false);
          return;
        }
        const chosenClip = dailyPool[Math.floor(Math.random() * dailyPool.length)];
        this.previewClipName = chosenClip;
        this.playAnimationUrl(chosenClip, {
          fadeSec: 0.36,
          loop: false,
          onFinished: () => {
            this.previewClipName = '';
            if (ctx.currentState === 'idle' && ctx.currentBehavior === 'none') {
              this.playAnimationUrl(coreIdlePool[0] || 'idle', { fadeSec: 0.40, loop: true });
              this.scheduleNextIdleVariation(false);
            }
          }
        });
      }, delayMs);
    },

    playNamedClipPreview(clipName, label = '', { onFinished = null, returnToIdle = true } = {}) {
      if (!this.gltfScene || !clipName) {
        if (typeof onFinished === 'function') onFinished();
        return false;
      }
      clearTimeout(this.idleVariationTimer);
      this.idleVariationTimer = null;
      const candidates = Array.isArray(clipName) ? clipName : [clipName];
      let chosen = '';
      for (const c of candidates) {
        if (!c) continue;
        const mapped = this.manifest?.animations?.[c];
        if (Array.isArray(mapped) && mapped.length > 0 && mapped[0]) { chosen = mapped[0]; break; }
        if (typeof mapped === 'string' && mapped.trim()) { chosen = mapped.trim(); break; }
        if (typeof c === 'string' && c.trim()) { chosen = c.trim(); break; }
      }
      const resolvedUrl = this.resolveAnimationUrl(chosen);
      this.previewClipName = chosen;
      if (label) {
        flashEngineChip(`🎬 ${label}`);
      }
      // Trigger matching micro-burst particles for vivid tactile preview
      if (/kiss|pet|squish|shy|hug|cat_wave/.test(chosen)) spawnBurst('pet');
      else if (/ban|jealous|tsun|glare|deny/.test(chosen)) spawnBurst('jealous');
      else if (/busy|error|stumble/.test(chosen)) spawnBurst('error');
      else if (/music|groove/.test(chosen)) spawnBurst('music');
      else if (/spin|magic|hover|command|happy|cheer/.test(chosen)) spawnBurst('happy');
      else if (/eat|nom/.test(chosen)) spawnBurst('wellness');

      const coreIdle = this.getAnimationPool('idle')[0] || 'idle';
      this.playAnimationUrl(resolvedUrl || chosen, {
        fadeSec: 0.24,
        loop: false,
        onFinished: () => {
          this.previewClipName = '';
          if (returnToIdle && ctx.currentBehavior === 'none') {
            this.playAnimationUrl(ctx.currentState === 'idle' ? coreIdle : (this.getAnimationPool(ctx.currentState)[0] || coreIdle), {
              fadeSec: 0.34,
              loop: true
            });
            if (ctx.currentState === 'idle') this.scheduleNextIdleVariation(false);
          }
          if (typeof onFinished === 'function') onFinished();
        }
      });
      return true;
    },

    getHeadScreenPos() {
      if (!this.camera || !this.gltfScene || !this.libs) return null;
      const headBone = this.vrm?.humanoid?.getRawBoneNode('head') || this.genericRig?.bones?.head;
      if (!headBone) return null;
      const v = new this.libs.THREE.Vector3();
      headBone.getWorldPosition(v);
      v.project(this.camera);
      const w = window.innerWidth || 220;
      const h = window.innerHeight || 220;
      return {
        x: (v.x * 0.5 + 0.5) * w,
        y: (-v.y * 0.5 + 0.5) * h,
        scale: Math.max(0.65, Math.min(1.6, (w / 220) * (this.packId === 'doujie-heisi' || this.packId === 'claude-ojou' || this.packId === 'gpt-dragon' ? 0.62 : 1.0)))
      };
    },

    syncEmotionTargetsForState(st) {
      const t = { happy: 0, angry: 0, sad: 0, surprised: 0, relaxed: 0 };
      switch (st) {
        case 'happy':
          t.happy = 0.86;
          break;
        case 'jealous':
          t.angry = 0.85;
          break;
        case 'error':
          t.sad = 0.82;
          break;
        case 'approval':
          t.surprised = 0.76;
          break;
        case 'thinking':
          t.relaxed = 0.35;
          break;
        case 'speaking':
          t.happy = 0.38;
          break;
        case 'sleeping':
          t.relaxed = 0.65;
          break;
        default:
          // Warm gentle micro-smile in idle so anime face always looks welcoming
          t.happy = this.archetype === 'ojou' ? 0.08 : 0.14;
          break;
      }
      this.emotionTargets = t;
    },

    transitionToActiveSlot(fadeSec = 0.32) {
      clearTimeout(this.idleVariationTimer);
      this.idleVariationTimer = null;

      // Behavior priority overrides daemon state motion
      if (ctx.currentBehavior === 'dragged' || ctx.currentBehavior === 'falling') {
        const pool = this.getAnimationPool('dragged');
        this.emotionTargets = { happy: 0, angry: 0, sad: 0, surprised: 0.82, relaxed: 0 };
        this.playAnimationUrl(pool[0] || 'dragged', { fadeSec: 0.24, loop: true, slotHint: 'dragged' });
        return;
      }

      if (ctx.currentBehavior === 'peek_left' || ctx.currentBehavior === 'peek_right') {
        const pool = this.getAnimationPool('peek');
        this.emotionTargets = { happy: 0.68, angry: 0, sad: 0, surprised: 0, relaxed: 0 };
        this.playAnimationUrl(pool[0] || 'approval', { fadeSec: 0.30, loop: true, slotHint: 'peek' });
        return;
      }

      if (ctx.currentBehavior === 'patrol') {
        const pool = this.getAnimationPool('patrol');
        const chosen = pool[Math.floor(Math.random() * pool.length)];
        this.syncEmotionTargetsForState('idle');
        this.playAnimationUrl(chosen || 'patrol', {
          fadeSec: 0.28,
          loop: true,
          slotHint: 'patrol',
          timeScale: Math.max(0.55, Math.min(1.35, ctx.patrolSpeedRatio || 1.0))
        });
        return;
      }

      const effectiveState = (ctx.speechActive && ctx.currentState === 'idle') ? 'speaking' : ctx.currentState;
      this.syncEmotionTargetsForState(effectiveState);

      const pool = this.getAnimationPool(effectiveState);

      if (effectiveState === 'idle') {
        this.idlePoolIdx = 0;
        const idleRate = this.isGenericGlb
          ? 1.0
          : (this.archetype === 'ojou' ? 0.80 : (this.archetype === 'genki' ? 1.08 : 0.94));
        this.playAnimationUrl(pool[0] || 'idle', {
          fadeSec: Math.max(0.32, fadeSec),
          loop: true,
          slotHint: 'idle',
          timeScale: idleRate
        });
        this.scheduleNextIdleVariation(true);
        return;
      }

      if (effectiveState === 'approval' && pool.length >= 2) {
        // Surprised alert -> attention wave loop!
        this.playAnimationUrl(pool[0], {
          fadeSec: 0.28,
          loop: false,
          slotHint: 'approval',
          onFinished: () => {
            if (ctx.currentState === 'approval' && ctx.currentBehavior === 'none') {
              this.playAnimationUrl(pool[1], { fadeSec: 0.32, loop: true, slotHint: 'approval' });
            }
          }
        });
        return;
      }

      const chosen = pool[Math.floor(Math.random() * pool.length)];
      this.playAnimationUrl(chosen || effectiveState, { fadeSec, loop: true, slotHint: effectiveState });
    },

    prewarmCoreClips() {
      if ((!this.vrm && !this.gltfScene) || !this.libs?.retarget) return;
      const token = this.loadToken;
      const urls = new Set([
        ...this.getAnimationPool('idle').slice(0, 2),
        ...this.getAnimationPool('patrol').slice(0, 1),
        ...this.getAnimationPool('pet').slice(0, 1),
        ...this.getAnimationPool('poke').slice(0, 1),
        ...this.getAnimationPool('happy').slice(0, 1),
        ...this.getAnimationPool('working').slice(0, 1)
      ]);
      const queue = Array.from(urls).filter(Boolean);
      const step = () => {
        if (token !== this.loadToken || queue.length === 0) return;
        const nextUrl = queue.shift();
        const task = this.isGenericGlb
          ? this.libs.retarget.loadExternalClipForGenericModel(nextUrl, this.gltfScene, this.genericRig, {
              modelKey: this.modelKey
            })
          : (this.vrm ? this.libs.retarget.loadRetargetedClip({
              url: nextUrl,
              vrm: this.vrm,
              modelKey: this.modelKey
            }) : Promise.resolve());
        Promise.resolve(task).catch(() => {}).finally(() => {
          setTimeout(step, 90);
        });
      };
      setTimeout(step, 450);
    },

    async load(modelUrl, manifest = {}, effectivePackId = '', options = {}) {
      const libs = await this.ensureLibs();
      const { THREE, GLTFLoader, FBXLoader, VRMLoaderPlugin, VRMUtils, retarget } = libs;
      this.ensureStage();
      this.unload();

      const myToken = ++this.loadToken;
      this.manifest = manifest || {};
      this.packId = effectivePackId || manifest?.id || 'custom-3d';
      this.archetype = resolvePackArchetype(manifest, this.packId);
      document.body.setAttribute('data-archetype', this.archetype);

      const customization = manifest?.customization || {};
      const cleanModelUrl = String(modelUrl || '').split('?')[0].toLowerCase();
      const isFbx = cleanModelUrl.endsWith('.fbx');
      const companionPropRel = String(manifest?.companionProp || '').trim();

      let gltf = null;
      let fbxGroup = null;
      if (isFbx) {
        const fbxLoader = new FBXLoader();
        fbxLoader.crossOrigin = 'anonymous';
        fbxGroup = await fbxLoader.loadAsync(modelUrl);
      } else {
        const loader = new GLTFLoader();
        loader.crossOrigin = 'anonymous';
        loader.register((parser) => new VRMLoaderPlugin(parser));
        gltf = await loader.loadAsync(modelUrl);
      }
      if (myToken !== this.loadToken) return;

      const vrm = gltf?.userData?.vrm || null;
      this.isFbxModel = isFbx;
      this.applyLightingPreset(customization.lightingPreset || 'warm_anime', !vrm);

      this.modelKey = `${this.packId}::${modelUrl}`;
      this.blinkTimer = 2.2;
      this.isBlinking = false;
      this.doubleBlinkPending = false;
      this.mouthOpen = 0;
      this.reactionOverride = null;
      this.currentBodyYaw = 0;
      this.targetBodyYaw = 0;
      this.pendulumAngle = 0;
      this.pendulumVel = 0;
      this.landingDipY = 0;
      this.landingDipVel = 0;
      this.idleFacing = 1;
      this.hasPreGazeQuats = false;
      this.hasGenericPreGazeQuats = false;
      this._lastStaticBob = 0;
      this.smoothNeckGazeQuat.identity();
      this.smoothHeadGazeQuat.identity();

      if (vrm) {
        this.isGenericGlb = false;
        this.vrm = vrm;
        this.gltfScene = vrm.scene;
        this.gltfAnimations = [];
        this.isVrm0 = String(vrm.meta?.metaVersion) === '0';

        try {
          if (typeof VRMUtils.removeUnnecessaryVertices === 'function') VRMUtils.removeUnnecessaryVertices(gltf.scene);
          if (typeof VRMUtils.removeUnnecessaryJoints === 'function') VRMUtils.removeUnnecessaryJoints(gltf.scene);
        } catch (e) {}

        if (typeof VRMUtils.rotateVRM0 === 'function') {
          VRMUtils.rotateVRM0(vrm);
        }
        if (vrm.lookAt) {
          vrm.lookAt.target = this.lookAtTarget;
        }
        retarget.ensureLookAtProxy(vrm);
        this.buildExpressionLookup(vrm);
        this.enhanceMaterialsAndCustomization(vrm.scene, customization, { isGenericPbr: false });
        const headScale = this.applyProportionPreset(customization);

        this.modelHolder.add(vrm.scene);
        this.mixer = new THREE.AnimationMixer(vrm.scene);

        // Apply initial idle animation frame BEFORE auto-framing so pose height is 100% accurate!
        const idlePool = this.getAnimationPool('idle');
        await this.playAnimationUrl(idlePool[0], { fadeSec: 0.01, loop: true });
        if (myToken !== this.loadToken) return;

        this.mixer.update(0.016);
        vrm.update(0.016);
        vrm.springBoneManager?.reset?.();
        this.avatarRoot.updateMatrixWorld(true);

        this.autoFrameAvatar(headScale);

        this.propsManager.configureForAvatar({
          vrm,
          isVrm0: this.isVrm0,
          metrics: this.metrics,
          accessories: customization.accessories || [],
          hasCompanionProp: Boolean(companionPropRel)
        });
      } else {
        // Hunyuan 3D 3.1 (.glb) + AutoRigging (.fbx / .glb) & generic 3D character pipeline
        const rawScene = isFbx ? fbxGroup : gltf.scene;
        const rawAnims = isFbx
          ? (Array.isArray(fbxGroup?.animations) ? fbxGroup.animations : [])
          : (Array.isArray(gltf?.animations) ? gltf.animations : []);

        this.isGenericGlb = true;
        this.vrm = null;
        this.isVrm0 = false;
        this.gltfScene = rawScene;
        this.gltfAnimations = rawAnims;

        // Discover humanoid bones in bind rest pose BEFORE mixer applies any animation
        this.genericRig = retarget.discoverGenericHumanoidBones(rawScene);

        // Bridge high-res PBR textures from manifest.textureSource (e.g. model/mesh_pbr.glb) if FBX lacks textures
        await this.bridgeExternalPbrTextures(rawScene, manifest, isFbx);
        if (myToken !== this.loadToken) return;

        this.enhanceMaterialsAndCustomization(rawScene, customization, { isGenericPbr: true });
        const headScale = this.applyProportionPreset(customization);

        this.modelHolder.add(rawScene);
        this.mixer = new THREE.AnimationMixer(rawScene);

        const idlePool = this.getAnimationPool('idle');
        await this.playAnimationUrl(idlePool[0] || 'idle', { fadeSec: 0.01, loop: true, slotHint: 'idle' });
        if (myToken !== this.loadToken) return;
        this.mixer.update(0.016);

        this.avatarRoot.updateMatrixWorld(true);
        this.autoFrameAvatar(headScale);

        this.propsManager.configureForAvatar({
          vrm: null,
          isVrm0: false,
          genericRig: this.genericRig,
          metrics: this.metrics,
          accessories: customization.accessories || [],
          hasCompanionProp: Boolean(companionPropRel)
        });
      }

      // Optional 1:1 Hunyuan 3D companion prop (e.g. dafeiyu's giant steaming rice cooker `model/prop_rice_cooker.glb`)
      if (companionPropRel) {
        const propUrl = this.resolvePackAssetUrl(companionPropRel);
        if (propUrl) {
          try {
            let propObj = null;
            if (propUrl.split('?')[0].toLowerCase().endsWith('.fbx')) {
              const pFbx = new FBXLoader();
              pFbx.crossOrigin = 'anonymous';
              propObj = await pFbx.loadAsync(propUrl);
            } else {
              const pGltf = new GLTFLoader();
              pGltf.crossOrigin = 'anonymous';
              const loadedProp = await pGltf.loadAsync(propUrl);
              propObj = loadedProp?.scene || null;
            }
            if (myToken !== this.loadToken) return;
            if (propObj) {
              this.enhanceMaterialsAndCustomization(propObj, {}, { isGenericPbr: true });
              const propInfo = this.propsManager.setCompanionProp(propObj, manifest?.companionPropConfig || {});
              if (propInfo && propInfo.rightExtent) {
                const charHalfW = (this.metrics.width || 0.55) * 0.5;
                const minX = Math.min(-charHalfW, (propInfo.baseX || 0) - (propInfo.propWidth || 0.4) * 0.55);
                const maxX = Math.max(charHalfW, (propInfo.baseX || 0) + (propInfo.propWidth || 0.4) * 0.55);
                this.metrics.width = Math.max(this.metrics.width || 0.55, (maxX - minX) * 1.08);
                this.metrics.companionCenterX = (minX + maxX) * 0.35;
                this.updateCameraFraming();
              }
            }
          } catch (propErr) {
            console.warn('[vrmEngine] companionProp load failed:', propUrl, propErr);
          }
        }
      }

      // Transition into current runtime state/behavior (or direct enter clip during pack switch) & pre-warm core animations
      let enterClipActive = false;
      const initCandidates = Array.isArray(options?.initialClipCandidates) ? options.initialClipCandidates : null;
      if (initCandidates && initCandidates.length > 0) {
        const pool = [];
        for (const c of initCandidates) {
          const mapped = this.manifest?.animations?.[c];
          if (Array.isArray(mapped) && mapped.length > 0) pool.push(mapped[0]);
          else if (typeof mapped === 'string' && mapped.trim()) pool.push(mapped.trim());
          else if (typeof c === 'string' && c.trim()) pool.push(c.trim());
        }
        if (pool.length > 0) {
          enterClipActive = this.playNamedClipPreview(pool[0], '', {
            returnToIdle: true,
            onFinished: options?.onInitialClipFinished || null
          });
        } else {
          this.transitionToActiveSlot(0.32);
        }
      } else {
        this.transitionToActiveSlot(0.32);
      }
      this.prewarmCoreClips();
      this.resize();
      return { enterClipActive };
    },

    onStateChanged(nextState) {
      if (!this.gltfScene) return;
      this.reactionOverride = null;
      this.transitionToActiveSlot(0.32);
    },

    onBehaviorChanged(prevBehavior, nextBehavior) {
      if (!this.gltfScene) return;
      if (nextBehavior === 'landed') {
        this.pendulumVel *= 0.2;
        this.landingDipVel = -(this.archetype === 'genki' ? 1.55 : (this.archetype === 'moe' ? 1.15 : 0.78));
      } else if (nextBehavior === 'none' && prevBehavior === 'patrol') {
        this.idleFacing = ctx.currentFacing;
      }
      if (nextBehavior !== 'landed') {
        this.transitionToActiveSlot(0.28);
      }
      syncShadowVisibility();
    },

    onAutonomousThought(propKind) {
      if (!this.gltfScene || ctx.currentState !== 'idle' || ctx.currentBehavior !== 'none') return;
      const tSec = performance.now() * 0.001;
      if (propKind === 'ramen' || propKind === 'boba' || propKind === 'music') {
        this.reactionOverride = {
          targets: { happy: 0.72, angry: 0, sad: 0, surprised: 0, relaxed: 0.2 },
          untilSec: tSec + 3.2
        };
      }
    },

    onInteract(action) {
      if (!this.gltfScene) return;
      const nowSec = performance.now() * 0.001;

      if (action === 'poke') {
        // Lower-body poke -> startled / cute annoyed reaction
        this.reactionOverride = {
          targets: { happy: 0, angry: 0.36, sad: 0, surprised: 0.85, relaxed: 0 },
          untilSec: nowSec + 1.9
        };
        if (this.isGenericGlb) {
          this.landingDipVel = 1.25;
        }
        const pool = this.getAnimationPool('poke');
        const chosen = pool[Math.floor(Math.random() * pool.length)];
        this.playAnimationUrl(chosen || 'poke', {
          fadeSec: 0.22,
          loop: false,
          onFinished: () => this.transitionToActiveSlot(0.36)
        });
      } else {
        // Upper-body headpat ('pet') or 'double_click' -> shy squint-smile enjoying headpat!
        const isDouble = action === 'double_click';
        this.reactionOverride = {
          targets: { happy: 0.88, angry: 0, sad: 0, surprised: 0, relaxed: isDouble ? 0.15 : 0.42 },
          untilSec: nowSec + 2.2
        };
        if (this.isGenericGlb) {
          this.landingDipVel = 1.15;
        }
        const pool = this.getAnimationPool(isDouble ? 'happy' : 'pet');
        const chosen = pool[Math.floor(Math.random() * pool.length)];
        this.playAnimationUrl(chosen || 'pet', {
          fadeSec: 0.26,
          loop: false,
          onFinished: () => this.transitionToActiveSlot(0.38)
        });
      }
    },

    updateExpressionsAndLipSync(dt, tSec) {
      if (!this.vrm) return;

      // 1. Natural blinking (with occasional cute double-blink; closed eyes while sleeping)
      let blinkWeight = 0;
      if (ctx.currentState === 'sleeping') {
        blinkWeight = 1.0;
      } else {
        this.blinkTimer -= dt;
        if (!this.isBlinking && this.blinkTimer <= 0) {
          this.isBlinking = true;
          this.blinkProgress = 0;
        }
        if (this.isBlinking) {
          this.blinkProgress += dt / 0.135;
          blinkWeight = Math.sin(Math.min(1, this.blinkProgress) * Math.PI);
          if (this.blinkProgress >= 1) {
            this.isBlinking = false;
            if (!this.doubleBlinkPending && Math.random() < 0.18) {
              this.doubleBlinkPending = true;
              this.blinkTimer = 0.13;
            } else {
              this.doubleBlinkPending = false;
              this.blinkTimer = 2.4 + Math.random() * 2.9;
            }
          }
        }
      }

      // 2. Smooth Audio RMS 5-Vowel Blended Lip-Sync ('aa' primary + cosine-modulated 'ih'/'ou'/'oh'/'ee')
      const isSpeaking = (ctx.currentState === 'speaking' || ctx.speechActive);
      const liveFresh = (performance.now() - ctx.lastLiveAmpAt) < 320;
      const synthFallback = (!liveFresh && isSpeaking)
        ? (0.18 + Math.abs(Math.sin(tSec * 8.4)) * 0.36 + Math.abs(Math.cos(tSec * 5.3)) * 0.16)
        : 0;
      const rawEnergy = isSpeaking ? Math.max(ctx.smoothAmp * 1.42, synthFallback) : 0;
      const desiredMouth = isSpeaking ? Math.max(0.05, Math.min(0.96, rawEnergy)) : 0;
      const mouthRate = desiredMouth > this.mouthOpen ? 22.0 : 14.0;
      this.mouthOpen += (desiredMouth - this.mouthOpen) * Math.min(1, dt * mouthRate);

      const m = this.mouthOpen;
      if (m > 0.015) {
        const modI = 0.5 + 0.5 * Math.cos(tSec * 7.6);
        const modU = 0.5 + 0.5 * Math.cos(tSec * 5.2 + 1.9);
        const modO = 0.5 + 0.5 * Math.sin(tSec * 6.1 + 0.8);
        this.setExpressionSafe('aa', m * (0.68 + 0.32 * Math.sin(tSec * 9.2)));
        this.setExpressionSafe('ih', m * 0.30 * modI);
        this.setExpressionSafe('ou', m * 0.26 * modU);
        this.setExpressionSafe('oh', m * 0.32 * modO);
        this.setExpressionSafe('ee', m * 0.16 * (1 - modU));
      } else {
        this.setExpressionSafe('aa', 0);
        this.setExpressionSafe('ih', 0);
        this.setExpressionSafe('ou', ctx.currentState === 'jealous' ? 0.28 : 0); // Cute angry pout!
        this.setExpressionSafe('oh', 0);
        this.setExpressionSafe('ee', 0);
      }

      // 3. Smoothly interpolated emotional BlendShapes
      if (this.reactionOverride && tSec >= this.reactionOverride.untilSec) {
        this.reactionOverride = null;
      }
      const activeTargets = this.reactionOverride ? this.reactionOverride.targets : this.emotionTargets;
      const emoLerp = Math.min(1, dt * 8.5);
      let happyW = 0;
      for (const emo of ['happy', 'angry', 'sad', 'surprised', 'relaxed']) {
        let targetW = activeTargets[emo] || 0;
        // Soften mouth-conflicting happy weight slightly during wide speech so lip-sync stays crisp
        if (emo === 'happy' && isSpeaking && m > 0.25) {
          targetW = Math.min(targetW, 0.42);
        }
        this.emotionWeights[emo] += (targetW - this.emotionWeights[emo]) * emoLerp;
        if (emo === 'happy') happyW = this.emotionWeights[emo];
        this.setExpressionSafe(emo, this.emotionWeights[emo]);
      }

      // Prevent eye clipping when 'happy' already squints eyelids closed
      const effectiveBlink = ctx.currentState === 'sleeping'
        ? 1.0
        : Math.max(0, blinkWeight * (1 - happyW * 0.72));
      this.setExpressionSafe('blink', effectiveBlink);
    },

    applyPostMixerGazeOverlay(dt) {
      if (!this.vrm?.humanoid || !this.libs) return;
      const { THREE } = this.libs;
      const neckNorm = this.vrm.humanoid.getNormalizedBoneNode('neck');
      const headNorm = this.vrm.humanoid.getNormalizedBoneNode('head');
      if (!headNorm) return;

      // Save clean animation-only quaternions right after mixer.update(dt)
      if (neckNorm) this.preGazeNeckQuat.copy(neckNorm.quaternion);
      this.preGazeHeadQuat.copy(headNorm.quaternion);
      this.hasPreGazeQuats = true;

      const suppressGaze = (ctx.currentState === 'sleeping');
      const gx = suppressGaze ? 0 : Math.max(-1, Math.min(1, ctx.smoothLookX));
      const gy = suppressGaze ? 0 : Math.max(-1, Math.min(1, ctx.smoothLookY));

      // Account for body yaw so she still looks naturally toward cursor when turned slightly
      const compensatedYaw = Math.max(-0.52, Math.min(0.52, gx * 0.44 - this.currentBodyYaw * 0.32));
      // Remember: after VRMUtils.rotateVRM0, VRM 0.0 normalized local X/Z are negated vs VRM 1.0!
      const signXZ = this.isVrm0 ? -1 : 1;
      const pitch = gy * 0.24 * signXZ;
      const roll = -gx * 0.08 * signXZ;

      const slerpAlpha = 1 - Math.exp(-dt * 9.5);
      const _euler = new THREE.Euler(0, 0, 0, 'YXZ');
      const _targetQ = new THREE.Quaternion();

      if (neckNorm) {
        _euler.set(pitch * 0.36, compensatedYaw * 0.36, roll * 0.35, 'YXZ');
        _targetQ.setFromEuler(_euler);
        this.smoothNeckGazeQuat.slerp(_targetQ, slerpAlpha);
        neckNorm.quaternion.multiply(this.smoothNeckGazeQuat);
      }

      _euler.set(pitch * 0.64, compensatedYaw * 0.64, roll * 0.65, 'YXZ');
      _targetQ.setFromEuler(_euler);
      this.smoothHeadGazeQuat.slerp(_targetQ, slerpAlpha);
      headNorm.quaternion.multiply(this.smoothHeadGazeQuat);

      // Drive 3D eyeballs via lookAtTarget in world space
      if (this.lookAtTarget && this.camera) {
        const h = this.metrics.height || 1.55;
        this.lookAtTarget.position.set(
          gx * 1.15,
          h * 0.78 - gy * 0.65,
          Math.max(1.2, this.camera.position.z * 0.85)
        );
      }
    },

    updateProceduralGenericGlb(dt, tSec) {
      if (!this.isGenericGlb || !this.gltfScene || !this.libs) return;
      const { THREE } = this.libs;
      this.proceduralPhase += dt;

      const rig = this.genericRig;
      const hasActiveClip = Boolean(this.activeAction);
      const breath = Math.sin(this.proceduralPhase * 2.15);
      const sway = Math.sin(this.proceduralPhase * 1.15);

      if (rig?.hasRig) {
        const applyWorldDeltaOnBone = (slot, worldDeltaQ) => {
          const bone = rig.bones[slot];
          if (!bone) return;
          const restW = rig.restWorldQuats?.[slot];
          if (restW) {
            // Convert character-space world rotation delta into bone's arbitrary local coordinate frame
            const localDelta = restW.clone().invert().multiply(worldDeltaQ).multiply(restW);
            bone.quaternion.multiply(localDelta);
          } else {
            bone.quaternion.multiply(worldDeltaQ);
          }
        };

        // 1. Procedural 60fps humanoid breathing, weight shift & state motion when no clip is active
        if (!hasActiveClip) {
          for (const slot of ['hips', 'spine', 'chest', 'upperChest', 'neck', 'head', 'leftUpperArm', 'rightUpperArm', 'leftUpperLeg', 'rightUpperLeg']) {
            if (rig.bones[slot] && rig.restQuats[slot]) {
              rig.bones[slot].quaternion.copy(rig.restQuats[slot]);
            }
          }

          const _e = new THREE.Euler(0, 0, 0, 'YXZ');
          const _dq = new THREE.Quaternion();
          const st = (ctx.speechActive && ctx.currentState === 'idle') ? 'speaking' : ctx.currentState;

          if (ctx.currentBehavior === 'patrol') {
            const stride = Math.sin(this.proceduralPhase * 8.6);
            if (rig.bones.hips) {
              _e.set(0.03, stride * 0.08, stride * 0.035, 'YXZ');
              applyWorldDeltaOnBone('hips', _dq.setFromEuler(_e));
            }
            if (rig.bones.leftUpperLeg) {
              _e.set(stride * 0.36, 0, 0, 'YXZ');
              applyWorldDeltaOnBone('leftUpperLeg', _dq.setFromEuler(_e));
            }
            if (rig.bones.rightUpperLeg) {
              _e.set(-stride * 0.36, 0, 0, 'YXZ');
              applyWorldDeltaOnBone('rightUpperLeg', _dq.setFromEuler(_e));
            }
            if (rig.bones.leftUpperArm) {
              _e.set(-stride * 0.24, 0, 0, 'YXZ');
              applyWorldDeltaOnBone('leftUpperArm', _dq.setFromEuler(_e));
            }
            if (rig.bones.rightUpperArm) {
              _e.set(stride * 0.24, 0, 0, 'YXZ');
              applyWorldDeltaOnBone('rightUpperArm', _dq.setFromEuler(_e));
            }
          } else {
            const torsoSlot = rig.bones.chest ? 'chest' : (rig.bones.spine ? 'spine' : null);
            const pitchAmp = st === 'sleeping' ? 0.045 : (st === 'happy' ? 0.045 : 0.026);
            const rollSway = st === 'happy' ? Math.sin(this.proceduralPhase * 4.4) * 0.065 : sway * 0.022;
            if (torsoSlot) {
              _e.set(breath * pitchAmp + (st === 'working' ? 0.08 : 0), sway * 0.018, rollSway, 'YXZ');
              applyWorldDeltaOnBone(torsoSlot, _dq.setFromEuler(_e));
            }
            if (rig.bones.hips) {
              _e.set(0, -sway * 0.02, -sway * 0.018, 'YXZ');
              applyWorldDeltaOnBone('hips', _dq.setFromEuler(_e));
            }
            if (st === 'thinking' && rig.bones.head) {
              _e.set(-0.05, 0.06, 0.11 + Math.sin(this.proceduralPhase * 1.6) * 0.03, 'YXZ');
              applyWorldDeltaOnBone('head', _dq.setFromEuler(_e));
            } else if (st === 'speaking' && rig.bones.head) {
              const nod = Math.sin(this.proceduralPhase * 7.2) * (0.03 + ctx.smoothAmp * 0.06);
              _e.set(nod, Math.sin(this.proceduralPhase * 2.4) * 0.04, 0, 'YXZ');
              applyWorldDeltaOnBone('head', _dq.setFromEuler(_e));
            }
          }
        }

        // 2. Save clean post-mixer/post-procedural neck & head quaternions, then overlay gentle cohesive micro-gaze
        //    (primary 3D cursor turn is carried by avatarRoot.rotation.y so head/scarf/torso NEVER shear apart!)
        const neckBone = rig.bones.neck;
        const headBone = rig.bones.head;
        if (neckBone) this.preGazeGenericNeckQuat.copy(neckBone.quaternion);
        if (headBone) this.preGazeGenericHeadQuat.copy(headBone.quaternion);
        this.hasGenericPreGazeQuats = Boolean(neckBone || headBone);

        const suppressGaze = (ctx.currentState === 'sleeping');
        const gx = suppressGaze ? 0 : Math.max(-1, Math.min(1, ctx.smoothLookX));
        const gy = suppressGaze ? 0 : Math.max(-1, Math.min(0.30, ctx.smoothLookY));
        const compensatedYaw = Math.max(-0.11, Math.min(0.11, gx * 0.10));
        const pitch = gy * 0.07;
        const roll = -gx * 0.03;
        const slerpAlpha = 1 - Math.exp(-dt * 9.0);
        const _gEuler = new THREE.Euler(0, 0, 0, 'YXZ');
        const _targetQ = new THREE.Quaternion();

        if (neckBone) {
          _gEuler.set(pitch * 0.35, compensatedYaw * 0.35, roll * 0.35, 'YXZ');
          _targetQ.setFromEuler(_gEuler);
          this.smoothNeckGazeQuat.slerp(_targetQ, slerpAlpha);
          applyWorldDeltaOnBone('neck', this.smoothNeckGazeQuat);
        }
        if (headBone) {
          const factor = neckBone ? 0.65 : 1.0;
          _gEuler.set(pitch * factor, compensatedYaw * factor, roll * factor, 'YXZ');
          _targetQ.setFromEuler(_gEuler);
          this.smoothHeadGazeQuat.slerp(_targetQ, slerpAlpha);
          applyWorldDeltaOnBone('head', this.smoothHeadGazeQuat);
        }
      } else if (!hasActiveClip) {
        // Unrigged static mesh (e.g. raw Hunyuan3D sculpture): gentle alive floating & patrol stride bounce!
        const walkBounce = ctx.currentBehavior === 'patrol'
          ? Math.abs(Math.sin(this.proceduralPhase * 9.5)) * 0.045 * this.metrics.height
          : 0;
        const bob = breath * 0.008 * this.metrics.height + walkBounce;
        this.modelHolder.position.y += (bob - (this._lastStaticBob || 0));
        this._lastStaticBob = bob;
      }
    },

    updateBodyKinematicsAndShadow(dt, tSec, pointerRecentlyActive) {
      // 1. Natural gaze turnaround in idle when cursor lingers on one side
      if (ctx.currentState === 'idle' && ctx.currentBehavior === 'none' && pointerRecentlyActive && !ctx.isDragging && Math.abs(ctx.smoothLookX) > 0.48) {
        const desiredFace = ctx.smoothLookX >= 0 ? 1 : -1;
        if (desiredFace !== this.idleFacing) {
          this.oppositeGazeHoldSec += dt;
          if (this.oppositeGazeHoldSec >= 0.65 && (tSec - this.lastIdleTurnAtSec) >= 1.4) {
            this.idleFacing = desiredFace;
            this.oppositeGazeHoldSec = 0;
            this.lastIdleTurnAtSec = tSec;
          }
        } else {
          this.oppositeGazeHoldSec = Math.max(0, this.oppositeGazeHoldSec - dt * 2.0);
        }
      }

      // 2. Smooth 3D Y-axis body rotation:
      //    - Patrol walking: turns ±45°~58° smoothly toward walking direction!
      //    - Screen-edge peek: angles toward center of screen + cute side lean!
      let desiredYaw = 0;
      let desiredRoll = 0;
      let desiredPitch = 0;

      if (ctx.currentBehavior === 'patrol') {
        const turnAngle = this.isGenericGlb
          ? 0.45
          : (this.archetype === 'genki' ? 0.98 : (this.archetype === 'ojou' ? 0.74 : 0.84));
        desiredYaw = ctx.currentFacing * turnAngle;
        if (this.activeAction) {
          this.activeAction.setEffectiveTimeScale(Math.max(0.50, Math.min(1.38, ctx.patrolSpeedRatio || 1.0)));
        }
      } else if (ctx.currentBehavior === 'peek_left') {
        desiredYaw = 0.42;
        desiredRoll = -0.24;
      } else if (ctx.currentBehavior === 'peek_right') {
        desiredYaw = -0.42;
        desiredRoll = 0.24;
      } else if (ctx.currentBehavior === 'none') {
        if (this.isGenericGlb) {
          // Turn the whole 3D figure smoothly toward cursor so upper & lower body move as one unified 3D body!
          desiredYaw = this.idleFacing * 0.04 + ctx.smoothLookX * 0.18;
          desiredPitch = Math.max(-0.05, Math.min(0.04, ctx.smoothLookY * 0.045));
        } else if (ctx.currentState === 'idle') {
          desiredYaw = this.idleFacing * 0.08 + ctx.smoothLookX * 0.10;
        }
      }

      // 3. 3D Inertial Pendulum Swing during Drag / Falling (drives SpringBone hair & skirt flutter!)
      if (ctx.currentBehavior === 'dragged' || ctx.currentBehavior === 'falling' || ctx.isDragging) {
        const maxRad = 0.28;
        const targetSwing = Math.max(-maxRad, Math.min(maxRad, (-ctx.rawDragVx / 880) * maxRad - ctx.dragVelX * 0.14));
        const dangleWave = Math.sin(tSec * 5.4) * 0.035;
        this.pendulumVel += (-125 * (this.pendulumAngle - (targetSwing + dangleWave)) - 9.2 * this.pendulumVel) * dt;
        this.pendulumAngle = Math.max(-0.36, Math.min(0.36, this.pendulumAngle + this.pendulumVel * dt));
        desiredRoll += this.pendulumAngle;
        desiredPitch = Math.max(-0.18, Math.min(0.18, ctx.dragVelY * 0.12));
      } else {
        this.pendulumAngle *= Math.pow(0.008, dt);
        this.pendulumVel = 0;
      }

      // 4. Cushioned Landing Dip Spring
      if (Math.abs(this.landingDipY) > 0.0002 || Math.abs(this.landingDipVel) > 0.001) {
        this.landingDipVel += (-190 * this.landingDipY - 15.5 * this.landingDipVel) * dt;
        this.landingDipY += this.landingDipVel * dt;
      } else {
        this.landingDipY = 0;
        this.landingDipVel = 0;
      }

      const bodyLerp = 1 - Math.exp(-dt * 8.5);
      this.currentBodyYaw += (desiredYaw - this.currentBodyYaw) * bodyLerp;
      this.bodyRoll += (desiredRoll - this.bodyRoll) * (1 - Math.exp(-dt * 12.0));
      this.bodyPitch += (desiredPitch - this.bodyPitch) * (1 - Math.exp(-dt * 10.0));

      this.avatarRoot.rotation.set(this.bodyPitch, this.currentBodyYaw, this.bodyRoll);
      this.avatarRoot.position.y = Math.max(-0.16 * this.metrics.height, Math.min(0.16 * this.metrics.height, this.landingDipY * 0.08 * this.metrics.height));

      // 5. Dynamic Contact Shadow under 3D feet
      const airborne = (
        ctx.currentBehavior === 'dragged' ||
        ctx.currentBehavior === 'falling' ||
        ctx.currentBehavior === 'peek_left' ||
        ctx.currentBehavior === 'peek_right' ||
        ctx.isDragging
      );
      let jumpLiftM = Math.max(0, this.avatarRoot.position.y);
      if (this.libs) {
        const hipsRaw = this.vrm?.humanoid?.getRawBoneNode('hips') || this.genericRig?.bones?.hips;
        if (hipsRaw) {
          const hp = new this.libs.THREE.Vector3();
          hipsRaw.getWorldPosition(hp);
          jumpLiftM += Math.max(0, hp.y - (this.metrics.restHipsWorldY || 0.85) * 1.04);
        }
      }
      const normLift = Math.min(1, jumpLiftM / Math.max(0.25, this.metrics.height * 0.25));
      const targetShadowScale = airborne ? 0.52 : (1.0 - normLift * 0.34);
      const targetShadowOpacity = airborne ? 0.0 : (1.0 - normLift * 0.62);
      const shLerp = 1 - Math.exp(-dt * 14);
      this.shadowScale += (targetShadowScale - this.shadowScale) * shLerp;
      this.shadowOpacity += (targetShadowOpacity - this.shadowOpacity) * shLerp;
      contactShadow.style.transform = `scale(${this.shadowScale.toFixed(3)})`;
      contactShadow.style.opacity = this.shadowOpacity.toFixed(3);
    },

    update(dt, tSec, pointerRecentlyActive = false) {
      if (!this.gltfScene || !this.renderer || ctx.activeEngine !== 'vrm') return;

      // 1. Restore clean pre-gaze neck/head quaternions before AnimationMixer tick
      if (this.vrm?.humanoid && this.hasPreGazeQuats) {
        const neckNorm = this.vrm.humanoid.getNormalizedBoneNode('neck');
        const headNorm = this.vrm.humanoid.getNormalizedBoneNode('head');
        if (neckNorm) neckNorm.quaternion.copy(this.preGazeNeckQuat);
        if (headNorm) headNorm.quaternion.copy(this.preGazeHeadQuat);
      } else if (this.isGenericGlb && this.hasGenericPreGazeQuats && this.genericRig?.bones) {
        if (this.genericRig.bones.neck) this.genericRig.bones.neck.quaternion.copy(this.preGazeGenericNeckQuat);
        if (this.genericRig.bones.head) this.genericRig.bones.head.quaternion.copy(this.preGazeGenericHeadQuat);
      }

      // 2. Advance 60fps skeletal AnimationMixer (VRMA / BVH / GLB crossFade blending)
      if (this.mixer) {
        this.mixer.update(dt);
      }

      // 3. Apply 5-vowel RMS lip-sync, natural blinking, emotional BlendShapes & smooth head/neck gaze
      if (this.vrm) {
        this.updateExpressionsAndLipSync(dt, tSec);
        this.applyPostMixerGazeOverlay(dt);
      } else {
        this.updateProceduralGenericGlb(dt, tSec);
      }

      // 4. Update 3D patrol body turn, drag pendulum inertia, landing cushion & shadow
      this.updateBodyKinematicsAndShadow(dt, tSec, pointerRecentlyActive);

      // 5. Step VRM (humanoid raw transfer + expressions + lookAt eyeballs + 60fps SpringBone hair/skirt!)
      if (this.vrm) {
        this.vrm.update(dt);
      }
      this.avatarRoot.updateMatrixWorld(true);

      // 6. Update 3D bone-mounted accessories & 3D autonomous-life floating theater props
      if (this.propsManager) {
        this.propsManager.update(dt, tSec, {
          state: (ctx.speechActive && ctx.currentState === 'idle') ? 'speaking' : ctx.currentState,
          behavior: ctx.currentBehavior,
          systemMood: ctx.systemMonitorEnabled ? ctx.systemMood : 'normal',
          peripherals: ctx.peripheralsState,
          activeProp: null,
          dragVx: ctx.rawDragVx
        });
      }

      // 7. Render crisp antialiased 3D frame
      this.renderer.render(this.scene, this.camera);
    },

    resize() {
      if (!this.renderer || !this.camera) return;
      const w = Math.max(100, vrmCanvas.clientWidth || window.innerWidth);
      const h = Math.max(100, vrmCanvas.clientHeight || window.innerHeight);
      this.renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2.0));
      this.renderer.setSize(w, h, false);
      this.camera.aspect = w / h;
      this.updateCameraFraming();
    }
  };


    return vrmEngine;
  };
})();
