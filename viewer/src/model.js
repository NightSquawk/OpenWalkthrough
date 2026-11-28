import * as THREE from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";
import { GLTFLoader } from "three/addons/loaders/GLTFLoader.js";
import { OBJLoader } from "three/addons/loaders/OBJLoader.js";
import { PLYLoader } from "three/addons/loaders/PLYLoader.js";
import { icon } from "./icons.js";

function disposeModel(root) {
  const geometries = new Set(),
    materials = new Set(),
    textures = new Set();
  root?.traverse((node) => {
    if (node.geometry) geometries.add(node.geometry);
    for (const mat of [].concat(node.material || [])) {
      materials.add(mat);
      for (const value of Object.values(mat))
        if (value?.isTexture) textures.add(value);
    }
  });
  for (const texture of textures) {
    texture.dispose();
    texture.source?.data?.close?.();
  }
  for (const material of materials) material.dispose();
  for (const geometry of geometries) geometry.dispose();
}
function verifyEmbedded(buffer) {
  const head = new DataView(buffer);
  if (
    buffer.byteLength < 20 ||
    head.getUint32(0, true) !== 0x46546c67 ||
    head.getUint32(12, true) > buffer.byteLength - 20 ||
    head.getUint32(16, true) !== 0x4e4f534a
  )
    throw Error("This file does not contain a supported binary glTF model.");
  const data = JSON.parse(
    new TextDecoder().decode(
      new Uint8Array(buffer, 20, head.getUint32(12, true)),
    ),
  );
  for (const asset of [...(data.images || []), ...(data.buffers || [])])
    if (asset.uri && !asset.uri.startsWith("data:"))
      throw Error(
        "This model references separate files. Export a GLB with embedded textures to preview it.",
      );
}
async function loadModel(blob, ext) {
  const buffer = await blob.arrayBuffer();
  if (ext === "obj") {
    const object = new OBJLoader().parse(new TextDecoder().decode(buffer));
    return object;
  }
  if (ext === "ply") {
    const geometry = new PLYLoader().parse(buffer);
    const vertexColors = geometry.hasAttribute("color");
    if (!geometry.index)
      return new THREE.Points(
        geometry,
        new THREE.PointsMaterial({
          size: 0.026,
          vertexColors,
          color: vertexColors ? 0xffffff : 0x668777,
        }),
      );
    geometry.computeVertexNormals();
    return new THREE.Mesh(
      geometry,
      new THREE.MeshStandardMaterial({
        vertexColors,
        side: THREE.DoubleSide,
        color: vertexColors ? 0xffffff : 0xabaeaa,
      }),
    );
  }
  verifyEmbedded(buffer);
  const manager = new THREE.LoadingManager();
  manager.setURLModifier((url) => {
    if (/^(blob:|data:)/i.test(url)) return url;
    throw Error("External model resources are unsupported.");
  });
  const { scene } = await new GLTFLoader(manager).parseAsync(buffer, "");
  return scene;
}
export async function showModel({
  blob,
  ext,
  stage,
  tool,
  group,
  info,
  signal,
}) {
  const root = await loadModel(blob, ext);
  if (signal.aborted) {
    disposeModel(root);
    return;
  }
  const box = new THREE.Box3().setFromObject(root);
  if (box.isEmpty() || ![...box.min, ...box.max].every(Number.isFinite)) {
    disposeModel(root);
    throw Error("The file has no visible geometry.");
  }
  let renderer;
  try {
    renderer = new THREE.WebGLRenderer({
      antialias: true,
      alpha: true,
      preserveDrawingBuffer: false,
    });
  } catch {
    disposeModel(root);
    throw Error(
      "3D preview needs WebGL 2. Enable hardware acceleration or open this file on a compatible device.",
    );
  }
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.setClearColor(0xe9ece5, 0);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  const canvas = renderer.domElement;
  canvas.setAttribute("aria-label", "Interactive 3D model");
  canvas.tabIndex = 0;
  const scene = new THREE.Scene(),
    camera = new THREE.PerspectiveCamera(36, 1, 0.01, 1000),
    center = box.getCenter(new THREE.Vector3());
  scene.add(root, new THREE.HemisphereLight(0xffffff, 0xb8b6ad, 2.35));
  const sunlight = new THREE.DirectionalLight(0xfff2dc, 2.1);
  sunlight.position.set(4, 8, 5);
  scene.add(sunlight);
  const fill = new THREE.DirectionalLight(0xe1edff, 0.85);
  fill.position.set(-4, 6, -5);
  scene.add(fill);
  const radius = Math.max(
    box.getBoundingSphere(new THREE.Sphere()).radius,
    0.01,
  );
  const grid = new THREE.GridHelper(radius * 5, 36, 0xbac7b9, 0xcbd4c9);
  grid.position.set(center.x, box.min.y - 0.004 * radius, center.z);
  grid.material.transparent = true;
  grid.material.opacity = 0.53;
  scene.add(grid);
  stage.replaceChildren(canvas);
  const controls = new OrbitControls(camera, canvas);
  controls.target.copy(center);
  controls.minDistance = radius * 0.035;
  controls.maxDistance = radius * 14;
  controls.enableDamping = false;
  controls.maxPolarAngle = Math.PI * 0.96;
  camera.near = radius * 0.002;
  camera.far = radius * 100;
  const render = () => renderer.render(scene, camera);
  let initial = true;
  function frame() {
    const vert = THREE.MathUtils.degToRad(camera.fov / 2),
      angle = Math.min(vert, Math.atan(Math.tan(vert) * camera.aspect));
    const distance = (1.02 * radius) / Math.sin(angle);
    controls.target.copy(center);
    camera.position
      .copy(center)
      .addScaledVector(
        new THREE.Vector3(0.88, 0.86, 1.22).normalize(),
        distance,
      );
    controls.update();
    render();
  }
  function resize() {
    const w = Math.max(1, stage.clientWidth),
      h = Math.max(1, stage.clientHeight);
    camera.aspect = w / h;
    camera.updateProjectionMatrix();
    renderer.setSize(w, h, false);
    if (initial) {
      initial = false;
      frame();
    } else render();
  }
  const observer = new ResizeObserver(resize);
  observer.observe(stage);
  resize();
  controls.addEventListener("change", render);
  const mode = group();
  let orbitButton, panButton;
  const switchMode = (pan) => {
    controls.mouseButtons.LEFT = pan ? THREE.MOUSE.PAN : THREE.MOUSE.ROTATE;
    controls.touches.ONE = pan ? THREE.TOUCH.PAN : THREE.TOUCH.ROTATE;
    orbitButton.setAttribute("aria-pressed", String(!pan));
    panButton.setAttribute("aria-pressed", String(pan));
  };
  orbitButton = tool("Orbit", "orbit", () => switchMode(false), mode, true);
  panButton = tool("Pan", "pan", () => switchMode(true), mode, true);
  switchMode(false);
  const zoom = (scale) => {
    const direction = camera.position.clone().sub(controls.target);
    const distance = THREE.MathUtils.clamp(
      direction.length() * scale,
      controls.minDistance,
      controls.maxDistance,
    );
    camera.position.copy(controls.target).add(direction.setLength(distance));
    controls.update();
    render();
  };
  const zoomGroup = group();
  tool("Zoom out", "minus", () => zoom(1.25), zoomGroup);
  tool("Zoom in", "plus", () => zoom(0.8), zoomGroup);
  tool("Fit view", "fit", frame, group(), true);
  canvas.addEventListener(
    "keydown",
    (event) => {
      if (event.key === "+" || event.key === "=") zoom(0.8);
      else if (event.key === "-") zoom(1.25);
      else if (event.key.toLowerCase() === "f") frame();
      else return;
      event.preventDefault();
    },
    { signal },
  );
  let triangles = 0,
    points = 0;
  root.traverse((node) => {
    if (node.isMesh)
      triangles += Math.floor(
        (node.geometry.index?.count ??
          node.geometry.attributes.position?.count ??
          0) / 3,
      );
    if (node.isPoints) points += node.geometry.attributes.position.count;
  });
  info(points ? "Points" : "Triangles", (points || triangles).toLocaleString());
  const marker = document.createElement("div");
  marker.className = "stage-label";
  marker.append(icon("box"), document.createTextNode("Perspective"));
  stage.append(marker);
  signal.addEventListener(
    "abort",
    () => {
      observer.disconnect();
      controls.dispose();
      grid.geometry.dispose();
      grid.material.dispose();
      disposeModel(root);
      renderer.dispose();
      renderer.forceContextLoss();
    },
    { once: true },
  );
}
