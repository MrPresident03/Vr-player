# Makes player/Upscale.mlpackage out of Real-ESRGAN's published small general model
# (BSD 3-Clause, https://github.com/xinntao/Real-ESRGAN, release v0.2.5.0):
#   realesr-general-x4v3.pth as m.pth, realesr-general-wdn-x4v3.pth as wdn.pth
#   pip install numpy coremltools; python upscale_model.py
# Half of its denoising, as more of it makes skin look like plastic, and its four
# times averaged to twice the size. torch is not needed
import zipfile, pickle, collections, numpy as np
def load(path):
    z=zipfile.ZipFile(path); root=z.namelist()[0].split('/')[0]
    T={'FloatStorage':np.float32,'HalfStorage':np.float16,'LongStorage':np.int64}
    def rebuild(st,off,size,stride,*a):
        d,key=st; raw=np.frombuffer(z.read(f'{root}/data/{key}'),d)
        return np.lib.stride_tricks.as_strided(raw[off:],size,[s*raw.itemsize for s in stride]).copy()
    class U(pickle.Unpickler):
        def find_class(s,m,n):
            if (m,n)==('torch._utils','_rebuild_tensor_v2'): return rebuild
            if (m,n)==('collections','OrderedDict'): return collections.OrderedDict
            if m=='torch' and n in T: return T[n]
            raise ValueError((m,n))   # nothing else may be built from the file
        def persistent_load(s,p): return (p[1],p[2])
    d=U(z.open(f'{root}/data.pkl')).load(); return d.get('params',d.get('params_ema',d))
def mixed(strength):
    a,b=load('m.pth'),load('wdn.pth'); return {k:strength*a[k]+(1-strength)*b[k] for k in a}

import numpy as np, coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
w=mixed(.5); ids=sorted({int(k.split('.')[1]) for k in w}); N=512
@mb.program(input_specs=[mb.TensorSpec(shape=(1,3,N,N),dtype=types.fp32)],opset_version=ct.target.macOS13)
def prog(picture):
    x=mb.mul(x=picture,y=np.float32(1/255)); h=x
    for i in ids:
        W=w[f'body.{i}.weight']
        h=mb.conv(x=h,weight=W,bias=w[f'body.{i}.bias'],pad_type='custom',pad=[1,1,1,1]) if W.ndim==4 else mb.prelu(x=h,alpha=W.reshape(-1))
    y=mb.pixel_shuffle(x=h,upscale_factor=4)
    near=mb.upsample_nearest_neighbor(x=x,scale_factor_height=4,scale_factor_width=4)
    y=mb.avg_pool(x=mb.add(x=y,y=near),kernel_sizes=[2,2],strides=[2,2],pad_type='valid')
    return mb.clip(x=mb.mul(x=y,y=np.float32(255)),alpha=np.float32(0),beta=np.float32(255),name='sharper')
m=ct.convert(prog,convert_to='mlprogram',compute_precision=ct.precision.FLOAT16,minimum_deployment_target=ct.target.macOS13)
s=m.get_spec()
from coremltools.proto import FeatureTypes_pb2 as F
for f,n in ((s.description.input[0],N),(s.description.output[0],2*N)):
    f.type.imageType.width=n; f.type.imageType.height=n; f.type.imageType.colorSpace=F.ImageFeatureType.ColorSpace.Value('RGB'); print(f.name,str(f.type).replace('\n',' '))
s.description.metadata.shortDescription='Real-ESRGAN general x4v3 (half denoise), averaged to 2x'; s.description.metadata.license='BSD 3-Clause, Xintao Wang'
m2=ct.models.MLModel(s,weights_dir=m.weights_dir,skip_model_load=True); m2.save('Upscale.mlpackage')
