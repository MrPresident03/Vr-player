// NASA's models come packed (Draco); Blender from pip can't unpack them.
// node unpack.mjs out-folder a.glb b.glb …
import { NodeIO } from '@gltf-transform/core'
import { ALL_EXTENSIONS } from '@gltf-transform/extensions'
import draco3d from 'draco3d'
import path from 'node:path'
const [out, ...files] = process.argv.slice(2)
const io = new NodeIO().registerExtensions(ALL_EXTENSIONS)
  .registerDependencies({ 'draco3d.decoder': await draco3d.createDecoderModule() })
for (const file of files) {
  const doc = await io.read(file)
  for (const e of doc.getRoot().listExtensionsUsed()) if (/draco|meshopt/i.test(e.extensionName)) e.dispose()
  const to = path.join(out, path.basename(file).replace(/[^\w.-]+/g, '-').toLowerCase())
  await io.write(to, doc)
  const r = doc.getRoot()
  console.log(to, r.listMeshes().length, 'meshes', r.listMaterials().length, 'materials', r.listTextures().length, 'textures')
}
