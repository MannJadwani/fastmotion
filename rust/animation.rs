//! Compile the numeric, side-effect-free subset of a Remotion composition once.
//! Invalid or unsupported programs are declined, so the host can run React.
use serde_json::Value;
use std::{ptr, slice};

const MAX_BYTES: usize = 1 << 20;
const MAX_OUTPUTS: usize = 1024;
const MAX_NODES: usize = 16384;
const MAX_DEPTH: usize = 48;
const MAX_KEYS: usize = 256;

pub struct Program(Vec<Expr>);

enum Expr {
    Number(f64),
    Frame,
    Fps,
    Duration,
    Window(i64, i64),
    Unary(fn(f64) -> f64, Box<Expr>),
    Binary(fn(f64, f64) -> f64, Box<Expr>, Box<Expr>),
    Interpolate(Box<Expr>, Box<Curve>),
    Spring(Box<Expr>, Box<Expr>, Spring),
}

#[derive(Clone, Copy)]
struct Time {
    frame: f64,
    fps: f64,
    duration: f64,
}

fn js_round(x: f64) -> f64 {
    // JS ties go toward +infinity. Preserve negative zero for [-0.5, 0).
    if x - x.floor() < 0.5 {
        x.floor()
    } else {
        x.ceil()
    }
}

fn finite(x: f64) -> Option<f64> {
    x.is_finite().then_some(x)
}

impl Expr {
    fn compile(value: &Value, depth: usize, budget: &mut usize) -> Option<Self> {
        if depth > MAX_DEPTH {
            return None;
        }
        *budget = budget.checked_sub(1)?;
        if let Some(x) = value.as_f64() {
            return Some(Self::Number(finite(x)?));
        }
        let (op, args) = value.as_array()?.split_first()?;
        let mut sub = |arg| Self::compile(arg, depth + 1, budget).map(Box::new);
        Some(match (op.as_str()?, args) {
            ("window", [from, duration]) => {
                let start = from.as_i64()?;
                let length = duration.as_i64()?;
                if length <= 0 {
                    return None;
                }
                Self::Window(start, start.checked_add(length)?)
            }
            ("frame", []) => Self::Frame,
            ("fps", []) => Self::Fps,
            ("duration", []) => Self::Duration,
            ("interpolate", [x, xs, ys, l, r, e]) => {
                Self::Interpolate(sub(x)?, Box::new(Curve::new(xs, ys, l, r, e)?))
            }
            ("spring", [frame, fps, config]) => {
                Self::Spring(sub(frame)?, sub(fps)?, Spring::new(config)?)
            }
            (op, [a]) => Self::Unary(
                match op {
                    "neg" => |x| -x,
                    "round" => js_round,
                    "floor" => f64::floor,
                    "ceil" => f64::ceil,
                    "abs" => f64::abs,
                    "sin" => f64::sin,
                    "cos" => f64::cos,
                    _ => return None,
                },
                sub(a)?,
            ),
            (op, [a, b]) => Self::Binary(
                match op {
                    "+" => |a, b| a + b,
                    "-" => |a, b| a - b,
                    "*" => |a, b| a * b,
                    "/" => |a, b| a / b,
                    "%" => |a, b| a % b,
                    "**" => f64::powf,
                    "min" => f64::min,
                    "max" => f64::max,
                    _ => return None,
                },
                sub(a)?,
                sub(b)?,
            ),
            _ => return None,
        })
    }

    fn eval(&self, time: Time) -> Option<f64> {
        finite(match self {
            Expr::Number(x) => *x,
            Expr::Window(first, end) => {
                if time.frame >= *first as f64 && time.frame < *end as f64 {
                    1.0
                } else {
                    0.0
                }
            }
            Expr::Frame => time.frame,
            Expr::Fps => time.fps,
            Expr::Duration => time.duration,
            Expr::Unary(f, a) => f(a.eval(time)?),
            Expr::Binary(f, a, b) => f(a.eval(time)?, b.eval(time)?),
            Expr::Interpolate(x, curve) => curve.sample(x.eval(time)?),
            Expr::Spring(frame, fps, spring) => {
                spring.sample(frame.eval(time)?, fps.eval(time)?)?
            }
        })
    }
}

#[derive(Clone, Copy)]
enum Outside {
    Extend,
    Clamp,
    Identity,
}

impl Outside {
    fn parse(v: &Value) -> Option<Self> {
        Some(match v.as_str()? {
            "extend" => Self::Extend,
            "clamp" => Self::Clamp,
            "identity" => Self::Identity,
            _ => return None,
        })
    }
}

struct Curve {
    x: Vec<f64>,
    y: Vec<f64>,
    left: Outside,
    right: Outside,
    ease: fn(f64) -> f64,
}

impl Curve {
    fn new(xs: &Value, ys: &Value, l: &Value, r: &Value, e: &Value) -> Option<Self> {
        fn keys(v: &Value) -> Option<Vec<f64>> {
            let keys = v.as_array()?;
            if !(1..=MAX_KEYS).contains(&keys.len()) {
                return None;
            }
            keys.iter().map(|k| finite(k.as_f64()?)).collect()
        }
        let x = keys(xs)?;
        let y = keys(ys)?;
        if y.len() != x.len() || x.windows(2).any(|pair| pair[1] <= pair[0]) {
            return None;
        }
        let ease: fn(f64) -> f64 = match e.as_str()? {
            "linear" => |t| t,
            "quad" => |t| t * t,
            "cubic" => |t| t * t * t,
            "inOutQuad" => |t| {
                if t < 0.5 {
                    2. * t * t
                } else {
                    1. - 2. * (1. - t) * (1. - t)
                }
            },
            _ => return None,
        };
        Some(Self {
            x,
            y,
            left: Outside::parse(l)?,
            right: Outside::parse(r)?,
            ease,
        })
    }
    fn sample(&self, mut input: f64) -> f64 {
        let last = self.x.len() - 1;
        if last == 0 {
            return self.y[0];
        }
        if input < self.x[0] {
            match self.left {
                Outside::Identity => return input,
                Outside::Clamp => input = self.x[0],
                Outside::Extend => {}
            }
        } else if input > self.x[last] {
            match self.right {
                Outside::Identity => return input,
                Outside::Clamp => input = self.x[last],
                Outside::Extend => {}
            }
        }
        let hi = self.x.partition_point(|&x| x < input).clamp(1, last);
        let lo = hi - 1;
        if self.y[lo] == self.y[hi] {
            return self.y[lo];
        }
        let t = (input - self.x[lo]) / (self.x[hi] - self.x[lo]);
        (self.ease)(t) * (self.y[hi] - self.y[lo]) + self.y[lo]
    }
}

struct Spring {
    omega: f64,
    damping_ratio: f64,
    clamp: bool,
}

impl Spring {
    fn new(config: &Value) -> Option<Self> {
        let config = config.as_object()?;
        if config.keys().any(|k| {
            !matches!(
                k.as_str(),
                "mass" | "stiffness" | "damping" | "overshootClamping"
            )
        }) {
            return None;
        }
        let number = |key: &str, default| {
            let n = config.get(key).map_or(Some(default), Value::as_f64)?;
            (n > 0. && n.is_finite()).then_some(n)
        };
        let m = number("mass", 1.)?;
        let k = number("stiffness", 100.)?;
        let damping_ratio = finite(number("damping", 10.)? / (2. * (m * k).sqrt()))?;
        let omega = finite((k / m).sqrt())?;
        let clamp = config
            .get("overshootClamping")
            .map_or(Some(false), Value::as_bool)?;
        Some(Self {
            omega,
            damping_ratio,
            clamp,
        })
    }

    fn sample(&self, frame: f64, fps: f64) -> Option<f64> {
        if fps <= 0. {
            return None;
        }
        // Remotion caps each integration interval at 64 ms, including the
        // final fraction of a frame. Solve the linear oscillator at the sum
        // of these intervals so a seek to a late frame costs constant time.
        let f = frame.max(0.);
        let t = f.floor() * (1. / fps).min(0.064) + (f.fract() / fps).min(0.064);
        let a = self.omega * t;
        let ratio = self.damping_ratio;
        let displacement = if ratio < 1. {
            let k = (1. - ratio * ratio).sqrt();
            let (s, c) = (k * a).sin_cos();
            (-ratio * a).exp() * (c + s * ratio / k)
        } else {
            // Remotion uses the critically damped solution for ratios >= 1.
            (-a).exp() * (1. + a)
        };
        let progress = finite(1. - displacement)?;
        Some(if self.clamp {
            progress.min(1.)
        } else {
            progress
        })
    }
}

impl Program {
    fn compile(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > MAX_BYTES {
            return None;
        }
        let root: Value = serde_json::from_slice(bytes).ok()?;
        let outputs = root.as_array()?;
        if !(1..=MAX_OUTPUTS).contains(&outputs.len()) {
            return None;
        }
        let mut budget = MAX_NODES;
        outputs
            .iter()
            .map(|v| Expr::compile(v, 0, &mut budget))
            .collect::<Option<Vec<_>>>()
            .map(Self)
    }
}

/// # Safety
/// The caller supplies a readable region of len bytes, valid during this call.
#[no_mangle]
pub unsafe extern "C" fn fm_compile(bytes: *const u8, len: usize) -> *mut Program {
    if bytes.is_null() || len > MAX_BYTES {
        return ptr::null_mut();
    }
    let data = unsafe { slice::from_raw_parts(bytes, len) };
    Program::compile(data).map_or(ptr::null_mut(), |p| Box::into_raw(Box::new(p)))
}

/// # Safety
/// The program must still be live. The output is a disjoint, aligned and
/// writable array of count doubles. Discard its contents if the result is false.
#[no_mangle]
pub unsafe extern "C" fn fm_evaluate(
    program: *const Program,
    frame: usize,
    fps: usize,
    duration: usize,
    out: *mut f64,
    count: usize,
) -> bool {
    let Some(program) = (unsafe { program.as_ref() }) else {
        return false;
    };
    if out.is_null() || count != program.0.len() || fps == 0 || duration == 0 {
        return false;
    }
    let time = Time {
        frame: frame as f64,
        fps: fps as f64,
        duration: duration as f64,
    };
    for (idx, expr) in program.0.iter().enumerate() {
        let Some(value) = expr.eval(time) else {
            return false;
        };
        unsafe { out.add(idx).write(value) };
    }
    true
}

/// # Safety
/// Pass a null pointer or an unfreed fm_compile result after all evaluations.
#[no_mangle]
pub unsafe extern "C" fn fm_destroy(program: *mut Program) {
    if !program.is_null() {
        unsafe { drop(Box::from_raw(program)) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample<const N: usize>(json: &[u8], frame: usize, fps: usize) -> [f64; N] {
        let mut out = [0.; N];
        unsafe {
            let p = fm_compile(json.as_ptr(), json.len());
            assert!(!p.is_null());
            assert!(fm_evaluate(p, frame, fps, 9000, out.as_mut_ptr(), N));
            fm_destroy(p);
        }
        out
    }

    #[test]
    fn sequence_excludes_the_first_frame_after_the_end() {
        let spec = br#"[["window",7,3]]"#;
        for (frame, expected) in [(6, 0.), (7, 1.), (9, 1.), (10, 0.)] {
            assert_eq!(sample(spec, frame, 30), [expected]);
        }
    }

    #[test]
    fn arithmetic_and_js_ties() {
        assert_eq!(sample(br#"[["%",["frame"],500],["*",100,["/",["frame"],["duration"]]],["/",["frame"],["fps"]],["round",-1.5],["round",2.5],["%",-11,3]]"#,900,30),[400.,10.,30.,-1.,3.,-2.]);
        assert!(js_round(-0.5).is_sign_negative());
    }

    #[test]
    fn extrapolation_and_piecewise_easing() {
        let spec = br#"[
            ["interpolate",["frame"],[10,20,30],[0,40,80],"identity","clamp","inOutQuad"],
            ["interpolate",["frame"],[10,20],[-5,5],"extend","extend","linear"],
            ["interpolate",["frame"],[0,10],[0,8],"extend","clamp","cubic"],
            ["interpolate",["frame"],[1],[3],"extend","identity","quad"]
        ]"#;
        assert_eq!(sample(spec, 5, 30), [5., -10., 1., 3.]);
        assert_eq!(sample(spec, 22, 30), [43.2, 7., 8., 3.]);
        assert_eq!(sample(spec, 40, 30), [80., 25., 8., 3.]);
    }

    #[test]
    fn matches_remotion_springs_at_fractional_and_low_fps_inputs() {
        let spec = br#"[
            ["spring",["frame"],["fps"],{}],
            ["spring",["frame"],["fps"],{"damping":20}],
            ["spring",["frame"],["fps"],{"damping":50}],
            ["spring",["frame"],["fps"],{"overshootClamping":true}],
            ["spring",["-",["frame"],4.75],10,{"mass":3,"stiffness":25,"damping":12}]
        ]"#;
        assert_eq!(sample(spec, 0, 30), [0.; 5]);
        let got = sample::<5>(spec, 10, 30);
        let expected = [
            1.1552855913778497,
            0.8454126954952398,
            0.8454126954952398,
            1.,
            0.3052143881810431,
        ];
        for (v, r) in got.into_iter().zip(expected) {
            assert!((v - r).abs() < 1e-12)
        }
    }

    #[test]
    fn fall_back_on_invalid_programs_and_non_finite_results() {
        for input in [
            r#"[]"#,
            r#"["frame"]"#,
            r#"[["frame",0]]"#,
            r#"[["interpolate",0,[1,1],[0,1],"clamp","extend","quad"]]"#,
            r#"[["spring",1,30,{"damping":0}]]"#,
            r#"[["spring",1,30,{"reverse":true}]]"#,
            r#"[["custom",1]]"#,
        ] {
            assert!(Program::compile(input.as_bytes()).is_none());
        }
        let deep = format!(
            "{}0{}",
            "[\"neg\",".repeat(MAX_DEPTH + 1),
            "]".repeat(MAX_DEPTH + 1)
        );
        assert!(Program::compile(format!("[{deep}]").as_bytes()).is_none());
        let div = br#"[["/",1,["frame"]]]"#;
        unsafe {
            let p = fm_compile(div.as_ptr(), div.len());
            let mut out = 0.;
            assert!(!fm_evaluate(p, 0, 30, 150, &mut out, 1));
            assert!(!fm_evaluate(p, 1, 30, 150, &mut out, 0));
            assert!(fm_evaluate(p, 2, 30, 150, &mut out, 1));
            assert_eq!(out, 0.5);
            fm_destroy(p);
        }
    }
}
