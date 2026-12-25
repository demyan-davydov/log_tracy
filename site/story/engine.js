// A live woodcut: draws meshes with WebGL2 as a print of three inks. The tone of a surface (a key
// light with shadows, a torch, a flash) sets how wide the black lines cut along its form are.
// Knows nothing of the story: actors.js builds the figures, acts.js moves them.

// ---- vectors and matrices (column-major)
export const V = {
  add: (a, b) => [a[0] + b[0], a[1] + b[1], a[2] + b[2]],
  sub: (a, b) => [a[0] - b[0], a[1] - b[1], a[2] - b[2]],
  mul: (a, k) => [a[0] * k, a[1] * k, a[2] * k],
  dot: (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2],
  cross: (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]],
  len: a => Math.hypot(a[0], a[1], a[2]),
  norm: a => { const l = Math.hypot(a[0], a[1], a[2]) || 1; return [a[0] / l, a[1] / l, a[2] / l]; },
  mix: (a, b, t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t],
};
export const M = {
  id: () => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
  mul(...all) {
    return all.reduce((a, b) => {
      const o = new Array(16);
      for (let c = 0; c < 4; c++) for (let r = 0; r < 4; r++)
        o[c * 4 + r] = a[r] * b[c * 4] + a[4 + r] * b[c * 4 + 1] + a[8 + r] * b[c * 4 + 2] + a[12 + r] * b[c * 4 + 3];
      return o;
    });
  },
  t: (x, y, z) => [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1],
  s: (x, y = x, z = x) => [x, 0, 0, 0, 0, y, 0, 0, 0, 0, z, 0, 0, 0, 0, 1],
  rx(a) { const c = Math.cos(a), s = Math.sin(a); return [1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, 0, 0, 0, 1]; },
  ry(a) { const c = Math.cos(a), s = Math.sin(a); return [c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 0, 0, 0, 1]; },
  rz(a) { const c = Math.cos(a), s = Math.sin(a); return [c, s, 0, 0, -s, c, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]; },
  at: (m, p) => [0, 1, 2].map(r => m[r] * p[0] + m[4 + r] * p[1] + m[8 + r] * p[2] + m[12 + r]),
  // the y axis from a to b, the length unscaled
  along(a, b, hint = [0, 0, 1]) {
    const y = V.norm(V.sub(b, a));
    let x = V.cross(y, hint);
    x = V.norm(V.len(x) < 1e-3 ? V.cross(y, [1, 0, 0]) : x);
    const z = V.cross(x, y);
    return [...x, 0, ...y, 0, ...z, 0, ...a, 1];
  },
  look(eye, to, up = [0, 1, 0]) {
    const z = V.norm(V.sub(eye, to)), x = V.norm(V.cross(up, z)), y = V.cross(z, x);
    return [x[0], y[0], z[0], 0, x[1], y[1], z[1], 0, x[2], y[2], z[2], 0, -V.dot(x, eye), -V.dot(y, eye), -V.dot(z, eye), 1];
  },
  persp(fov, aspect, near, far) {
    const f = 1 / Math.tan(fov / 2);
    return [f / aspect, 0, 0, 0, 0, f, 0, 0, 0, 0, (far + near) / (near - far), -1, 0, 0, 2 * far * near / (near - far), 0];
  },
  // for normals: the cofactors of the upper 3x3
  normal(m) {
    const a = [m[0], m[1], m[2]], b = [m[4], m[5], m[6]], c = [m[8], m[9], m[10]];
    return [...V.cross(b, c), ...V.cross(c, a), ...V.cross(a, b)];
  },
};

// ---- meshes: a vertex is position, normal, hatch (across the lines, along them)
// A surface p(u, v), u and v in 0..1, normals by differences; hatch(u, v, p) in the units of p
export function surface(nu, nv, p, hatch, flip = false) {
  const data = [], index = [], e = 1e-3;
  for (let j = 0; j <= nv; j++) for (let i = 0; i <= nu; i++) {
    const u = i / nu, v = j / nv, at = p(u, v), w = Math.min(1 - 2 * e, Math.max(2 * e, v));
    const du = V.sub(p(u + e, w), p(u - e, w)), dv = V.sub(p(u, w + e), p(u, w - e));
    data.push(...at, ...V.mul(V.norm(V.cross(dv, du)), flip ? -1 : 1), ...hatch(u, v, at));
  }
  for (let j = 0; j < nv; j++) for (let i = 0; i < nu; i++) {
    const a = j * (nu + 1) + i, b = a + 1, c = a + nu + 1, d = c + 1;
    index.push(a, c, b, b, c, d);
  }
  return wind({ data, index });
}
// Winds every triangle to face along its normals: the outline draws back faces only
function wind(mesh) {
  const { data: d, index: ix } = mesh;
  const at = (i, o) => [d[i * 8 + o], d[i * 8 + o + 1], d[i * 8 + o + 2]];
  for (let i = 0; i < ix.length; i += 3) {
    const a = at(ix[i], 0), n = V.cross(V.sub(at(ix[i + 1], 0), a), V.sub(at(ix[i + 2], 0), a));
    const m = V.add(V.add(at(ix[i], 3), at(ix[i + 1], 3)), at(ix[i + 2], 3));
    if (V.dot(n, m) < 0) [ix[i + 1], ix[i + 2]] = [ix[i + 2], ix[i + 1]];
  }
  return mesh;
}
// One mesh of many: [[mesh, matrix], ...]. What is cast once and moves as one is drawn in one call
export function join(pieces) {
  const data = new Float32Array(pieces.reduce((n, [mesh]) => n + mesh.data.length, 0)), index = new Uint32Array(pieces.reduce((n, [mesh]) => n + mesh.index.length, 0));
  let o = 0, k = 0;
  for (const [{ data: d, index: ix }, m] of pieces) {
    const n = M.normal(m), volume = m[0] * n[0] + m[1] * n[1] + m[2] * n[2], way = Math.sign(volume), size = Math.cbrt(Math.abs(volume)), base = o / 8;
    for (let i = 0; i < d.length; i += 8, o += 8) {
      const x = d[i], y = d[i + 1], z = d[i + 2], a = d[i + 3], b = d[i + 4], c = d[i + 5];
      for (let r = 0; r < 3; r++) { data[o + r] = m[r] * x + m[4 + r] * y + m[8 + r] * z + m[12 + r]; data[o + 3 + r] = n[r] * a + n[3 + r] * b + n[6 + r] * c; }
      const l = way / (Math.hypot(data[o + 3], data[o + 4], data[o + 5]) || 1);
      for (let r = 3; r < 6; r++) data[o + r] *= l;
      data[o + 6] = d[i + 6] * size; data[o + 7] = d[i + 7] * size;
    }
    // a mirrored piece is wound the other way
    for (let i = 0; i < ix.length; i += 3) { index[k++] = base + ix[i]; index[k++] = base + ix[i + (way < 0 ? 2 : 1)]; index[k++] = base + ix[i + (way < 0 ? 1 : 2)]; }
  }
  return { data, index };
}
const TAU = Math.PI * 2;
// profile: [[radius, y], ...] from the bottom up; fold(angle, y) scales the radius
export function lathe(profile, nu = 40, { rings = true, fold = () => 1, steps = 5 } = {}) {
  const n = profile.length - 1, nv = n * steps, len = [0];
  const at = v => { // a Catmull-Rom curve through the points
    const x = Math.min(n - 1e-6, Math.max(0, v * n)), i = Math.floor(x), t = x - i, q = k => profile[Math.min(n, Math.max(0, i + k))];
    return [0, 1].map(c => { const [a, b, d, e] = [q(-1)[c], q(0)[c], q(1)[c], q(2)[c]]; return .5 * (2 * b + (d - a) * t + (2 * a - 5 * b + 4 * d - e) * t * t + (3 * b - a - 3 * d + e) * t ** 3); });
  };
  for (let j = 1; j <= nv; j++) { const a = at((j - 1) / nv), b = at(j / nv); len.push(len[j - 1] + Math.hypot(a[0] - b[0], a[1] - b[1])); }
  const rmax = Math.max(...profile.map(q => q[0]));
  return surface(nu, nv, (u, v) => { const [r, y] = at(v), a = u * TAU, k = Math.max(r, 0) * fold(a, y); return [Math.cos(a) * k, y, Math.sin(a) * k]; },
    (u, v) => rings ? [len[Math.round(v * nv)], u * TAU * rmax] : [u * TAU * rmax, len[Math.round(v * nv)]]);
}
export const ball = (r, nu = 28, nv = 18) => surface(nu, nv, (u, v) => { const a = u * TAU, b = (v - .5) * Math.PI; return [Math.cos(a) * Math.cos(b) * r, Math.sin(b) * r, Math.sin(a) * Math.cos(b) * r]; }, (u, v) => [v * Math.PI * r, u * TAU * r]);
// a limb of length l along +y with round ends
export const limb = (l, r0, r1, nu = 16) => lathe([[0, -r0], [r0 * .72, -r0 * .7], [r0, 0], [(r0 + r1) / 2, l / 2], [r1, l], [r1 * .72, l + r1 * .7], [0, l + r1]], nu, { steps: 3 });
// a tube along path(t), radius r(t)
export function tube(path, r, nv = 24, nu = 10) {
  const frame = v => { const a = path(Math.max(0, v - .01)), b = path(Math.min(1, v + .01)), y = V.norm(V.sub(b, a)); let x = V.cross(y, [.13, .21, .97]); x = V.norm(x); return [path(v), x, V.cross(x, y)]; };
  return surface(nu, nv, (u, v) => { const [c, x, z] = frame(Math.min(1, Math.max(0, v))), a = u * TAU, k = typeof r === 'function' ? r(v) : r; return V.add(c, V.add(V.mul(x, Math.cos(a) * k), V.mul(z, Math.sin(a) * k))); }, (u, v) => [v * 2, u]);
}
export function box(w, h, d) {
  const data = [], index = [], s = [w / 2, h / 2, d / 2];
  for (let ax = 0; ax < 3; ax++) for (const sg of [-1, 1]) {
    const b = (ax + 1) % 3, c = (ax + 2) % 3, base = data.length / 8;
    for (const [i, j] of [[-1, -1], [1, -1], [1, 1], [-1, 1]]) {
      const p = [0, 0, 0], n = [0, 0, 0]; p[ax] = sg * s[ax]; p[b] = i * s[b]; p[c] = j * s[c]; n[ax] = sg;
      const across = ax === 1 ? 2 : 1; data.push(...p, ...n, p[across], p[3 - ax - across] ?? 0);
    }
    index.push(base, base + 1, base + 2, base, base + 2, base + 3);
  }
  return wind({ data, index });
}

// ---- shaders
const NOISE = `
float hash(vec2 p){ p=fract(p*vec2(123.34,456.21)); p+=dot(p,p+45.32); return fract(p.x*p.y); }
float noise(vec2 p){ vec2 i=floor(p),f=fract(p); f=f*f*(3.-2.*f);
  return mix(mix(hash(i),hash(i+vec2(1,0)),f.x),mix(hash(i+vec2(0,1)),hash(i+vec2(1,1)),f.x),f.y); }
// Ink of lines across h.x covering k (0..1): the period stays within uLine/2..uLine pixels at any
// distance, every other line thins away as they crowd
float cut(vec2 h,float k,float grain){
  float w=(noise(h*grain)-.5)*.5+(noise(h*grain*3.1+7.)-.5)*.2;
  float d=max(length(vec2(dFdx(h.x),dFdy(h.x))),1e-6), l=log2(d*uLine), f=fract(l), P=exp2(floor(l));
  float x=h.x/P+w*.55;
  k+=(noise(vec2(floor(x+.5)*5.7,h.y*grain*2.3))-.5)*.34*smoothstep(0.,.25,k)*smoothstep(1.,.8,k);
  k=clamp(k*1.12-.05,0.,1.2);
  float e=abs(mod(x+1.,2.)-1.), o=abs(mod(x,2.)-1.), aa=d/P*1.1;
  float a=clamp((k*mix(.5,1.,f)-e)/aa+.5,0.,1.), b=clamp((k*mix(.5,0.,f)-o)/aa+.5,0.,1.);
  return max(a*step(.02,k),b*step(.04,k*(1.-f))); }
`;
const VS = `#version 300 es
layout(location=0) in vec3 aP; layout(location=1) in vec3 aN; layout(location=2) in vec2 aH;
uniform mat4 uVP,uM; uniform mat3 uN; uniform vec3 uOut; uniform vec2 uRes;
out vec3 vW,vN,vL; out vec2 vH;
void main(){ vec4 w=uM*vec4(aP,1.); vW=w.xyz; vL=aP; vN=normalize(uN*aN); vH=aH; gl_Position=uVP*w;
  if(uOut.x>0.){ vec4 q=uVP*vec4(w.xyz+vN*.01,1.); vec2 d=(q.xy/q.w-gl_Position.xy/gl_Position.w)*uRes; float l=length(d);
    if(l>1e-5) gl_Position.xy+=d/l*uOut.x*2./uRes*gl_Position.w; gl_Position.z+=uOut.y*gl_Position.w; } }`;
const FS = `#version 300 es
precision highp float; precision highp sampler2D;
in vec3 vW,vN,vL; in vec2 vH; out vec4 o;
uniform float uLine,uTime; uniform vec2 uRes;
uniform vec3 uEye,uLit,uMid,uInk,uTint; uniform vec4 uP,uQ; uniform int uPat; uniform float uGrain,uFlat,uSelf;
uniform mat4 uSM; uniform sampler2D uShadow; uniform sampler2D uText;
uniform vec3 uKey,uKeyD; uniform vec3 uKeyC; uniform vec3 uTor,uTorD; uniform vec3 uTorC; uniform vec4 uFla; uniform vec2 uAmb; uniform vec4 uClip; uniform vec4 uSolid;
uniform vec4 uHoles[8];
${NOISE}
float shade(vec3 n){ vec4 s=uSM*vec4(vW+n*.03,1.); vec3 q=s.xyz/s.w*.5+.5; if(s.w<0.||any(lessThan(q,vec3(0)))||any(greaterThan(q,vec3(1)))) return 1.;
  // compared here, not by a sampler2DShadow: in the simulator of iOS that one answers that all is in shadow
  vec2 t=q.xy*2048.,f=fract(t); ivec2 at=ivec2(floor(t)); vec3 x=vec3(1.-f.x,1.,f.x)*.5,y=vec3(1.-f.y,1.,f.y)*.5; float a=0.;
  for(int j=0;j<3;j++) for(int i=0;i<3;i++) a+=step(q.z-.0009,texelFetch(uShadow,clamp(at+ivec2(i,j)-1,0,2047),0).r)*x[i]*y[j];
  return a; }
float seg(vec2 p,vec2 a,vec2 b){ vec2 q=p-a,r=b-a; return length(q-r*clamp(dot(q,r)/dot(r,r),0.,1.)); }
float dashes(vec2 q,float gap){ float row=floor(q.y),x=q.x+hash(vec2(row,3.))*7.; float c=floor(x/1.7),r=hash(vec2(c,row)),L=.45+r*.9; float f=x-c*1.7; vec2 p=vec2(f-clamp(f,.22,.22+L),fract(q.y)-.5); return smoothstep(gap+.03,gap-.03,length(p*vec2(1.,.62))); }
void main(){
  if(uSolid.a>0.){ if(dot(vW,uClip.xyz)<uClip.w) discard; o=vec4(uSolid.rgb,1.); return; }
  if(dot(vW,uClip.xyz)<uClip.w) discard;
  vec3 N=normalize(vN); vec3 E=normalize(uEye-vW); if(dot(N,E)<0.&&!gl_FrontFacing) N=-N;
  vec3 lit=uLit,mid=uMid; vec2 h=vH; float add=0.,over=-1.; vec3 overC=vec3(0);
  float grain=uGrain;
  // the marks a pattern makes: over = its cover, overC its colour; add moves the tone
  vec3 L=uKey-vW; float dk=length(L); L/=dk;
  float key=max(dot(N,L),0.)*mix(1.,shade(N),uSelf)*smoothstep(uKeyC.x,uKeyC.y,dot(-L,uKeyD))*uKeyC.z;
  vec3 T=uTor-vW; float dt=length(T); T/=dt; float tm=smoothstep(uTorC.x,uTorC.y,dot(-T,uTorD))*min(uTorC.z,1.);
  float tor=(.35+.65*max(dot(N,T),0.))*tm*uTorC.z;
  vec3 F=uFla.xyz-vW; float df=length(F); float fla=uFla.w*max(dot(N,F/df),0.)/(1.+df*df*.05);
  float rim=pow(1.-max(dot(N,E),0.),3.)*uAmb.y;
  float inkOver=0.;
  if(uPat==1){ // the cut of a log. P: radius, seed, text amount, dash; Q: turn
    vec2 q=vL.xy; float a=atan(q.y,q.x),r=length(q)/uP.x;
    float wob=(noise(vec2(cos(a),sin(a))*2.2+uP.y)-.5)*.10*r+(noise(vec2(cos(a),sin(a))*7.+uP.y+r*3.)-.5)*.018; float rr=r+wob;
    h=vec2(rr*uP.x*1.0,a*r*uP.x); grain*=.6;
    float bark=smoothstep(.935,.945,rr); 
    add+=(noise(vec2(rr*26.,uP.y))-.5)*.28;
    // rays: the cracks of dry wood
    float cr=abs(fract(a/6.2831853*5.+uP.y*.37+noise(vec2(r*7.,uP.y))*.10)-.5); cr=smoothstep(.035*(1.-r)*r*1.6+.0008,.0,.5-cr)*step(.12,r)*step(hash(vec2(floor(a/6.2831853*5.+uP.y*.37+.5),uP.y)),.7)*step(r,.9);
    // rings of text, seen in the torch
    float rows=16.,x=rr*rows*1.06,ring=floor(x),v=fract(x); float mask=step(2.,ring)*step(ring,14.5);
    float rm=(ring+.5)/rows/1.06*uP.x, u=(1.5708-a+hash(vec2(ring,uP.y))*6.)*rm/(uP.x/rows*1.06)/27.; 
    float row=mod(ring*7.+floor(uP.y*13.),24.);
    float tx=texture(uText,vec2(u+uQ.x,(row+1.-clamp((v-.08)/.84,0.,1.))/30.)).r*mask*step(.08,v)*step(v,.92);
    float seen=clamp(tm*1.6*min(uTorC.z,1.)+uP.z,0.,1.);
    if(seen>.02){ add+=seen*.75*(1.-bark); inkOver=max(inkOver,tx*seen); 
      if(row==5.||row==14.){ lit=mix(lit,vec3(.98,.76,.0),seen*step(.03,v)*step(v,.97)*mask*uP.w); }
      if(row==9.||row==19.){ lit=mix(lit,vec3(.86,.36,.22),seen*step(.03,v)*step(v,.97)*mask*uP.w); mid=mix(mid,lit,seen*mask*uP.w);} }
    if(bark>.5){ lit=lit*.62; mid=mid*.45; add-=.25; h=vec2(a*uP.x*2.,r); }
    inkOver=max(inkOver,cr);
    for(int i=0;i<8;i++){ vec4 H=uHoles[i]; if(H.z<=0.) continue; vec2 d=vL.xy-H.xy; float b=atan(d.y,d.x),c=length(d)/H.z;
      float jag=1.+(noise(vec2(b*2.6+H.w*9.,H.w))-.5)*.5*H.w+(noise(vec2(cos(b)*2.,sin(b)*2.)+H.xy)-.5)*.22;
      float rimw=1.+.32*(.4+H.w); if(c<jag*rimw){ inkOver=0.; add=1.; lit=vec3(.99,.93,.80); if(c<jag){ inkOver=1.; } else { float sp=abs(fract(b*4.+noise(vec2(b*3.,1.)))-.5); inkOver=step(sp,.05)*.9; } } } }
  else if(uPat==2){ // bark, with the gallery of a beetle. P: grown to x, radius, scar, 0
    float x=vL.y,y=vH.x; float R=uP.y; 
    float ridge=noise(vec2(y*3.2,x*.55)); add+=(ridge-.55)*.9; 
    float lens=noise(vec2(y*5.,x*1.3)+9.); add-=smoothstep(.62,.7,lens)*.35;
    if(uP.z>0.){ float c=uQ.x+sin(x*1.25)*.34+sin(x*.53+1.)*.3; float edge=noise(vec2(x*3.,2.))*.12;
      float open=min(smoothstep(uQ.y-.2,uQ.y+.1,x),smoothstep(uP.x+.55,uP.x+.1,x));
      float d=abs(y-c), wood=step(d,(.60+edge*1.2+sin(x*2.1)*.08)*open);
      if(wood>0.){ lit=vec3(.985,.90,.72); mid=vec3(.88,.70,.45); h=vec2(y,x); add=-.18+(noise(vec2(y*9.,x*.7))-.5)*.9; if(d>(.53+edge*1.2+sin(x*2.1)*.08)*open) inkOver=1.;
        float g=1e3; float xx=min(x,uP.x); g=abs(y-c)*.86; if(x>uP.x) g=length(vec2(x-uP.x,y-c));
        float w1=.095+noise(vec2(x*6.,4.))*.03; float ink=step(g,w1);
        float n=floor(x/.36); for(float k=-1.;k<=1.;k++){ float bx=(n+k+.5)*.36; if(bx>uP.x-.35||bx<uQ.y+.4) continue; float s=mod(n+k,2.)*2.-1.; float cy=uQ.x+sin(bx*1.25)*.34+sin(bx*.53+1.)*.3; float L2=min(.36,(uP.x-.35-bx)*.4)*(.6+.6*hash(vec2(n+k,1.)));
          ink=max(ink,step(seg(vec2(x,y),vec2(bx,cy),vec2(bx+.16,cy+s*L2)),.034+.02*step(length(vec2(x,y)-vec2(bx+.16,cy+s*L2)),.05))); }
        inkOver=max(inkOver,ink*step(uQ.y+.25,x)); } } }
  else if(uPat==3){ // a trunk with windows. P: seed, lit share, width of a window
    float a=vH.x,y=vL.y; vec2 g=vec2(a/uP.z,y/(uP.z*1.35)); vec2 c=floor(g),f=fract(g)-.5; float r=hash(c+uP.x);
    add+=(noise(vec2(a*2.4,y*.3+uP.x))-.5)*.7;
    if(r<uP.y&&y>.8){ float w=max(abs(f.x)/.24,abs(f.y)/.32); if(w<1.25) { inkOver=1.; if(w<1.){ over=1.; overC=mix(vec3(1.,.77,.12),vec3(.99,.93,.78),step(.6,hash(c+3.))); if(abs(f.x)<.03||abs(f.y+.05)<.03) over=0.; } } } }
  else if(uPat==4){ // the face of the bug. P: mouth open, smile
    vec3 q=normalize(vL); vec2 f=vec2(atan(q.x,q.z),asin(q.y)); add+=.12;
    float mk=smoothstep(.0,.02,.34-abs(f.y-.30)-abs(f.x)*.05); if(q.z<-.35&&false) mk=0.; if(mk>.5){ inkOver=1.; }
    float w=.62+.12*uP.x, y0=-.12+ (f.x*f.x)*.55*uP.y; float dn=y0-.05-uP.x*.62*sqrt(max(0.,1.-f.x*f.x/(w*w)));
    if(abs(f.x)<w&&q.z>0.){ if(f.y<y0+.035&&f.y>dn-.035) inkOver=1.; if(uP.x>.12&&f.y<y0-.02&&f.y>dn+.03){ inkOver=0.; add=1.; if(f.y>y0-.17*min(1.,uP.x*2.)){ lit=mid=vec3(1.); inkOver=step(abs(fract(f.x*5.)-.5),.05); } else { lit=mid=vec3(.42,.10,.07); if(length((f-vec2(.04,dn+.08))*vec2(1.,1.6))<.24) lit=mid=vec3(.86,.36,.26); } } } }
  else if(uPat==5){ // the coat: shirt, tie, seam, buttons
    if(vL.z>0.){ float v=(vL.y-.98)*.62; float x=vL.x; if(vL.y>.98&&abs(x)<v){ lit=vec3(1.,.96,.87); mid=vec3(.92,.83,.66); add+=.2; if(abs(x)<.028+.02*(1.32-vL.y)*2.&&vL.y>1.0){ lit=vec3(.80,.29,.17); mid=vec3(.55,.18,.10);} }
      if(vL.y>.96&&abs(abs(x)-v)<.012) inkOver=1.; if(vL.y<=.98&&abs(x-.02)<.007) inkOver=1.;
      for(int i=0;i<3;i++){ float by=.72-float(i)*.13; if(length(vec2(x-.09,vL.y-by))<.026){ over=1.; overC=vec3(1.,.75,.0);} } } }
  else if(uPat==6){ // the shell: lines of a log
    vec2 q=vec2(vL.z*6.2,atan(abs(vL.x),vL.y)*3.6+.45); float d=dashes(q,.17); if(q.y>.95&&q.y<5.&&abs(vL.z)<.46){ float r=hash(vec2(floor((q.x+hash(vec2(floor(q.y),3.))*7.)/1.7),floor(q.y))); over=d; overC=r>.72?vec3(1.,.75,.0):(r<.12?vec3(.9,.34,.2):vec3(.72,.95,.78)); }
    if(abs(vL.x)<.012) inkOver=1.; }
  else if(uPat==7){ // the band of the hat, as on the icon
    float a=atan(vL.z,vL.x); vec2 q=vec2(a*3.2,(vL.y-uP.x)/uP.y); if(q.y>.25&&q.y<.75){ float c=floor(q.x/1.25),f=fract(q.x/1.25)-.5; float L=.18+.2*hash(vec2(c,2.)); float d=length(vec2(max(abs(f)-L,0.)*1.25*.36,(q.y-.5)*.5)); if(d<.1){ over=1.; overC=mod(c,3.)==0.?vec3(1.,.75,.0):vec3(.62,.60,.62);} } }
  else if(uPat==8){ // boards. P: width, turn
    vec2 q=uP.y>.5?vH.yx:vH; float b=floor(q.x/uP.x),f=fract(q.x/uP.x); h=q; add+=(hash(vec2(b,1.))-.5)*.22+(noise(vec2(q.x*7.,q.y*.5+b*9.))-.5)*.35; if(min(f,1.-f)*uP.x<.018) inkOver=1.; }
  else if(uPat==10){ // a slip of paper. P: its word (a cell under the lines of the log), the part of the cell it shows across and up
    vec2 q=vec2(vL.x/.42,vL.y/.30)*uP.yz+.5;
    if(vL.z>0.) inkOver=texture(uText,vec2((mod(uP.x,3.)+q.x)/3.,.8+.2*(floor(uP.x/3.)+1.-q.y)/3.)).r; }
  else if(uPat==9){ // wet ground: broken strokes
    add+=(noise(vec2(vW.x*.5,vW.z*1.8))-.5)*.45; }
  float tone=uAmb.x*(.55+.45*N.y)+key+tor+fla+rim+add*(key+tor+fla+uAmb.x+.12);
  if(uFlat>0.) tone=mix(tone,1.,uFlat);
  tone=clamp(tone,0.,1.);
  float k=1.-smoothstep(.02,.86,tone); if(tone<.07) k=1.2;
  if(uPat==1) k=max(k,.17); float ink=cut(h,k,grain); if(uFlat>=1.) ink=0.;
  float block=smoothstep(.40,.43,tone+(noise(vH*grain*1.7)-.5)*.12);
  vec3 c=mix(mid,lit,block); float warm=clamp(tm*uTorC.z,0.,1.)*max(dot(N,T),0.)*(1.-step(.0,-uTorC.z)); c=mix(c,c*uTint,warm*.55);
  if(over>0.) { float d=smoothstep(.05,.3,tone); c=mix(c,overC*mix(.35,1.,d),over); ink*=1.-over*.75; if(uPat==3){ c=overC; } }
  ink=max(ink,inkOver);
  if(uPat==3&&over>0.) ink=0.;
  // the wood of the printing block shows in solid ink
  float gr=noise(gl_FragCoord.xy/uLine*vec2(1.7,.16)); vec3 black=mix(uInk,mid,smoothstep(.80,.97,gr)*.28);
  o=vec4(mix(c,black,ink),1.);
}`;
const SHADOW_FS = `#version 300 es
precision mediump float; in vec3 vW; uniform vec4 uClip; void main(){ if(dot(vW,uClip.xyz)<uClip.w) discard; }`;
const QUAD_VS = `#version 300 es
void main(){ vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2); gl_Position=vec4(p*2.-1.,.9999,1.); }`;
// The sky: rings around the moon, itself a cut of a log
const SKY_FS = `#version 300 es
precision highp float; out vec4 o; uniform vec2 uRes; uniform float uLine; uniform vec4 uMoon; uniform vec3 uSky,uSkyLit,uInk; uniform vec3 uSkyP;
${NOISE}
void main(){ vec2 p=(gl_FragCoord.xy-uMoon.xy*uRes)/uRes.y; float r=length(p),a=atan(p.y,p.x); vec2 q=gl_FragCoord.xy/uRes;
  float wob=(noise(vec2(cos(a),sin(a))*2.+r*2.)-.5)*.05; float k=uSkyP.x+uSkyP.y*smoothstep(uMoon.z,uMoon.z+.95,r)+uSkyP.z*q.y; 
  float cl=noise(vec2(p.x*2.2,p.y*8.)+3.)*.6+noise(vec2(p.x*5.,p.y*19.))*.4; k+=(cl-.5)*.42;
  vec3 c=uSky; c=mix(c,uSkyLit,smoothstep(.02,.0,r-uMoon.z-.03-.03*noise(vec2(a*4.,1.))));
  float ink=cut(vec2(r+wob*r,a*.5),clamp(k,0.,1.1),3.);
  if(r<uMoon.z){ float m=r/uMoon.z; c=vec3(.99,.94,.83); float x=(m+(noise(vec2(cos(a),sin(a))*1.6)-.5)*.16)*8.; float d=abs(fract(x)-.5); float dash=step(.3,noise(vec2(a*3.+floor(x)*9.,floor(x)))); ink=smoothstep(.10+m*.06,.04,.5-d)*dash*.9; c=mix(c,vec3(.90,.76,.50),ink); ink=smoothstep(.97,.985,m); }
  float gr=noise(gl_FragCoord.xy/uLine*vec2(1.7,.16)); vec3 black=mix(uInk,uSky,smoothstep(.80,.97,gr)*.3);
  o=vec4(mix(c,black,ink),1.); }`;
const RAIN_FS = `#version 300 es
precision highp float; out vec4 o; uniform vec2 uRes; uniform float uTime,uAmount,uDark; uniform vec3 uCol;
float hash(vec2 p){ p=fract(p*vec2(123.34,456.21)); p+=dot(p,p+45.32); return fract(p.x*p.y); }
void main(){ vec2 p=gl_FragCoord.xy/uRes.y; p.x+=p.y*.22; float a=0.; for(float i=0.;i<3.;i++){ float s=26.+i*17.; vec2 q=vec2(p.x*s,p.y*(1.7+i*.5)+uTime*(3.4-i*.5)+hash(vec2(floor(p.x*s),i))*9.); vec2 c=floor(q),f=fract(q); float r=hash(c+i*7.); if(r<uAmount*.5) a=max(a,smoothstep(.11-.02*i,.04,abs(f.x-.5))*smoothstep(.0,.1,f.y)*smoothstep(.45+r*.6,.3+r*.6,f.y)); }
  o=vec4(mix(uCol,vec3(0.05,.04,.035),uDark),max(a*.85*(1.-uDark),uDark)); }`;

const hex = c => [1, 3, 5].map(i => parseInt(c.slice(i, i + 2), 16) / 255);
export const colour = hex;

export class Woodcut {
  constructor(canvas) {
    const gl = this.gl = canvas.getContext('webgl2', { antialias: true, alpha: false, powerPreference: 'high-performance' });
    if (!gl) throw new Error('no WebGL2');
    this.canvas = canvas;
    this.main = this.program(VS, FS); this.depth = this.program(VS, SHADOW_FS); this.sky = this.program(QUAD_VS, SKY_FS); this.rain = this.program(QUAD_VS, RAIN_FS);
    this.shadow = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, this.shadow);
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.DEPTH_COMPONENT24, 2048, 2048);
    for (const [k, v] of [[gl.TEXTURE_MIN_FILTER, gl.NEAREST], [gl.TEXTURE_MAG_FILTER, gl.NEAREST], [gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE]]) gl.texParameteri(gl.TEXTURE_2D, k, v);
    this.fbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, this.shadow, 0);
    gl.drawBuffers([gl.NONE]);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    this.none = gl.createVertexArray();
    this.text = gl.createTexture();
  }
  program(vs, fs) {
    const gl = this.gl, p = gl.createProgram();
    for (const [type, src] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
      const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s); gl.attachShader(p, s);
      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS) && !gl.isContextLost()) throw new Error(gl.getShaderInfoLog(s));
    }
    gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS) && !gl.isContextLost()) throw new Error(gl.getProgramInfoLog(p));
    const u = {};
    for (let i = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS) - 1; i >= 0; i--) { const n = gl.getActiveUniform(p, i).name; u[n.replace('[0]', '')] = gl.getUniformLocation(p, n); }
    return { p, u };
  }
  mesh({ data, index }) {
    const gl = this.gl, vao = gl.createVertexArray(); gl.bindVertexArray(vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(data), gl.STATIC_DRAW);
    [[0, 3, 0], [1, 3, 12], [2, 2, 24]].forEach(([l, n, o]) => { gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, n, gl.FLOAT, false, 32, o); });
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint32Array(index), gl.STATIC_DRAW);
    gl.bindVertexArray(null);
    return { vao, n: index.length };
  }
  // the writing (rings.js), white on black: 24 rows for the rings of the logs, then the words of the slips, three in a row
  setText(source) {
    const gl = this.gl; gl.bindTexture(gl.TEXTURE_2D, this.text);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, gl.RED, gl.UNSIGNED_BYTE, source); gl.generateMipmap(gl.TEXTURE_2D);
    const aniso = gl.getExtension('EXT_texture_filter_anisotropic'); if (aniso) gl.texParameterf(gl.TEXTURE_2D, aniso.TEXTURE_MAX_ANISOTROPY_EXT, 8);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  }
  // Prints a frame: { items: [[mesh, material, matrix]], camera, key, torch, flash, sky, ... } of acts.js
  render(f) {
    const { gl } = this, W = this.canvas.width, H = this.canvas.height, dpr = f.dpr ?? 1;
    const cam = f.camera, view = M.look(cam.eye, cam.to, [Math.sin(cam.roll ?? 0), Math.cos(cam.roll ?? 0), 0]);
    const proj = M.persp(cam.fov, W / H, .1, 160);
    if (cam.shift) { proj[8] = -cam.shift[0]; proj[9] = -cam.shift[1]; }
    const vp = M.mul(proj, view);
    const kd = V.norm(V.sub(f.key.to, f.key.at)), sm = M.mul(M.persp(f.key.fov, 1, f.key.near ?? 1, f.key.far ?? 60), M.look(f.key.at, f.key.to, Math.abs(kd[1]) > .98 ? [0, 0, 1] : [0, 1, 0]));
    const items = f.items;
    const none = [0, 0, 0, -1];
    // shadows
    gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo); gl.viewport(0, 0, 2048, 2048);
    gl.enable(gl.DEPTH_TEST); gl.depthMask(true); gl.disable(gl.BLEND); gl.clear(gl.DEPTH_BUFFER_BIT); gl.disable(gl.CULL_FACE);
    let { p, u } = this.depth; gl.useProgram(p);
    gl.uniformMatrix4fv(u.uVP, false, sm); gl.uniform3f(u.uOut, 0, 0, 0);
    for (const [mesh, mat, m] of items) { if (mat.noShadow) continue; gl.uniform4fv(u.uClip, mat.clip ?? none); gl.uniformMatrix4fv(u.uM, false, m); gl.bindVertexArray(mesh.vao); gl.drawElements(gl.TRIANGLES, mesh.n, gl.UNSIGNED_INT, 0); }
    // sky
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, W, H); gl.clear(gl.DEPTH_BUFFER_BIT);
    const line = (f.line ?? 6.5) * dpr;
    gl.disable(gl.DEPTH_TEST); ({ p, u } = this.sky); gl.useProgram(p); gl.bindVertexArray(this.none);
    let moon = [2, 2, 0, 0];
    if (f.moon) { const d = f.moon.at, q = [0, 1, 2, 3].map(r => vp[r] * d[0] + vp[4 + r] * d[1] + vp[8 + r] * d[2] + vp[12 + r]); moon = q[3] > 0 ? [q[0] / q[3] * .5 + .5, q[1] / q[3] * .5 + .5, f.moon.r, 0] : [2, 2, 0, 0]; }
    gl.uniform2f(u.uRes, W, H); gl.uniform1f(u.uLine, line * 1.25); gl.uniform4fv(u.uMoon, moon);
    gl.uniform3fv(u.uSky, f.sky.mid); gl.uniform3fv(u.uSkyLit, f.sky.lit); gl.uniform3fv(u.uInk, f.sky.ink); gl.uniform3fv(u.uSkyP, f.sky.tone);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    // figures
    gl.enable(gl.DEPTH_TEST); ({ p, u } = this.main); gl.useProgram(p);
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, this.shadow); gl.uniform1i(u.uShadow, 0);
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, this.text); gl.uniform1i(u.uText, 1); gl.activeTexture(gl.TEXTURE0);
    gl.uniformMatrix4fv(u.uVP, false, vp); gl.uniformMatrix4fv(u.uSM, false, sm);
    gl.uniform2f(u.uRes, W, H); gl.uniform1f(u.uLine, line); gl.uniform1f(u.uTime, f.time ?? 0); gl.uniform3fv(u.uEye, cam.eye);
    const cone = (l, i) => [Math.cos(l.cone * .5), Math.cos(l.cone * .5 * (l.soft ?? .93)), i];
    gl.uniform3fv(u.uKey, f.key.at); gl.uniform3fv(u.uKeyD, kd); gl.uniform3fv(u.uKeyC, cone({ cone: f.key.cone ?? f.key.fov * 1.6, soft: f.key.soft }, f.key.power ?? 1));
    const t = f.torch ?? { at: [0, 0, 0], to: [0, 0, 1], cone: .1, power: 0 };
    gl.uniform3fv(u.uTor, t.at); gl.uniform3fv(u.uTorD, V.norm(V.sub(t.to, t.at))); gl.uniform3fv(u.uTorC, cone(t, t.power)); gl.uniform3fv(u.uTint, [1, .93, .70]);
    gl.uniform4fv(u.uFla, f.flash ?? [0, 0, 0, 0]); gl.uniform2fv(u.uAmb, [f.ambient ?? .12, f.rim ?? .4]);
    const each = (outline) => {
      for (const [mesh, mat, m] of items) {
        if (outline && !mat.outline) continue;
        gl.uniformMatrix4fv(u.uM, false, m); gl.uniformMatrix3fv(u.uN, false, M.normal(m)); gl.uniform4fv(u.uClip, mat.clip ?? none);
        if (outline) { gl.uniform4f(u.uSolid, ...(mat.edge ?? f.edge ?? mat.ink), 1); gl.uniform3f(u.uOut, mat.outline * dpr, mat.push ?? .0004, 0); }
        else {
          gl.uniform3fv(u.uLit, mat.lit); gl.uniform3fv(u.uMid, mat.mid); gl.uniform3fv(u.uInk, mat.ink); gl.uniform1i(u.uPat, mat.pat ?? 0);
          gl.uniform4fv(u.uP, mat.p ?? [0, 0, 0, 0]); gl.uniform4fv(u.uQ, mat.q ?? [0, 0, 0, 0]); gl.uniform1f(u.uGrain, mat.grain ?? 6); gl.uniform1f(u.uFlat, mat.flat ?? 0); gl.uniform1f(u.uSelf, mat.shade ?? 1);
          if (mat.pat === 1) gl.uniform4fv(u.uHoles, mat.holes ?? new Float32Array(32));
        }
        gl.bindVertexArray(mesh.vao); gl.drawElements(gl.TRIANGLES, mesh.n, gl.UNSIGNED_INT, 0);
      }
    };
    gl.enable(gl.CULL_FACE); gl.cullFace(gl.FRONT); each(true);
    gl.disable(gl.CULL_FACE); gl.uniform4f(u.uSolid, 0, 0, 0, 0); gl.uniform3f(u.uOut, 0, 0, 0); each(false);
    // rain, and the dark that ends an act
    if (f.rain || f.dark) {
      gl.disable(gl.DEPTH_TEST); gl.enable(gl.BLEND); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
      ({ p, u } = this.rain); gl.useProgram(p); gl.bindVertexArray(this.none);
      gl.uniform2f(u.uRes, W, H); gl.uniform1f(u.uTime, f.time ?? 0); gl.uniform1f(u.uAmount, f.rain ?? 0); gl.uniform1f(u.uDark, f.dark ?? 0); gl.uniform3f(u.uCol, .99, .93, .8);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }
    gl.bindVertexArray(null);
  }
}
