use std::sync::{Arc, Weak};

use nexdesk_platform::{Injector, InputError, InputLease, NativeInput, Region};
use nexdesk_session::{
    collaboration::Problem,
    control::{Action, ActionKind},
};

use super::apply_action;

const MAX_PENDING: usize = 128;
const TEXT_BATCH_CHARS: usize = 32;

// The blocking worker owns the *same* lease as the control stream. Lending it
// out must neither revoke can_input nor let a click overtake a text commit.
pub(super) enum SessionInput<T: Injector> {
    Unavailable,
    Ready(InputLease<T>),
    Writing {
        permit: Option<Arc<()>>,
        pending: Vec<Action>,
    },
}

#[derive(Debug)]
pub(super) enum DispatchError {
    Unavailable,
    Overflow,
}

pub(crate) struct TextInput<T: Injector = NativeInput> {
    lease: InputLease<T>,
    permit: Weak<()>,
}

impl<T: Injector> TextInput<T> {
    pub(crate) fn write(
        mut self,
        mut text: &str,
        active: impl Fn() -> Result<(), Problem>,
    ) -> (Option<InputLease<T>>, Result<(), Problem>) {
        // Bound the amount of text already handed to the OS at any release,
        // display change, or revocation. Never split a Unicode scalar.
        while !text.is_empty() {
            if let Err(problem) = active() {
                return (Some(self.lease), Err(problem));
            }
            if self.permit.upgrade().is_none() {
                return (Some(self.lease), Err(Problem::Changed));
            }
            let end = text
                .char_indices()
                .nth(TEXT_BATCH_CHARS)
                .map_or(text.len(), |(i, _)| i);
            match self.lease.insert_text(&text[..end]) {
                Ok(()) => text = &text[end..],
                Err(InputError::Unsupported) => {
                    return (Some(self.lease), Err(Problem::Unsupported));
                }
                Err(InputError::Rejected | InputError::Unavailable) => {
                    return (None, Err(Problem::Unavailable));
                }
            }
        }
        (Some(self.lease), Ok(()))
    }
}

impl<T: Injector> SessionInput<T> {
    pub(super) fn new(input: Option<T>) -> Self {
        input.map_or(Self::Unavailable, |input| {
            Self::Ready(InputLease::new(input))
        })
    }

    pub(super) fn available(&self) -> bool {
        !matches!(self, Self::Unavailable)
    }

    pub(super) fn begin_text(&mut self) -> Result<TextInput<T>, Problem> {
        if matches!(self, Self::Writing { .. }) {
            return Err(Problem::Busy);
        }
        let Self::Ready(mut lease) = std::mem::replace(self, Self::Unavailable) else {
            return Err(Problem::Unavailable);
        };
        lease.release();
        let permit = Arc::new(());
        let input = TextInput {
            lease,
            permit: Arc::downgrade(&permit),
        };
        *self = Self::Writing {
            permit: Some(permit),
            pending: Vec::new(),
        };
        Ok(input)
    }

    pub(super) fn release(&mut self) {
        match self {
            Self::Unavailable => {}
            Self::Ready(lease) => lease.release(),
            Self::Writing { permit, pending } => {
                // The worker cannot keep the permit alive after a release or
                // the desktop being dropped, even if spawn_blocking is detached.
                *permit = None;
                pending.clear();
            }
        }
    }

    pub(super) fn send(&mut self, region: Region, action: Action) -> Result<(), DispatchError> {
        match self {
            Self::Unavailable => Err(DispatchError::Unavailable),
            Self::Ready(lease) => match apply_action(lease, region, action) {
                Ok(()) | Err(InputError::Unsupported) => Ok(()),
                Err(InputError::Rejected | InputError::Unavailable) => {
                    *self = Self::Unavailable;
                    Err(DispatchError::Unavailable)
                }
            },
            Self::Writing { pending, .. } => {
                if action.kind() == ActionKind::Move
                    && pending.last().is_some_and(|a| a.kind() == ActionKind::Move)
                {
                    pending.pop();
                }
                if pending.len() >= MAX_PENDING {
                    // Losing an arbitrary key-up could leave a modifier held.
                    self.release();
                    return Err(DispatchError::Overflow);
                }
                pending.push(action);
                Ok(())
            }
        }
    }

    pub(super) fn finish_text(
        &mut self,
        input: Option<InputLease<T>>,
        generation: u64,
        region: Option<Region>,
        active: impl Fn() -> bool,
    ) -> Result<(), DispatchError> {
        let Some(input) = input else {
            *self = Self::Unavailable;
            return Err(DispatchError::Unavailable);
        };
        let Self::Writing { pending, .. } = std::mem::replace(self, Self::Ready(input)) else {
            *self = Self::Unavailable;
            return Err(DispatchError::Unavailable);
        };
        if let Some(region) = region {
            for action in pending {
                if !active() {
                    self.release();
                    break;
                }
                if action.generation == generation {
                    self.send(region, action)?;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use nexdesk_platform::Input;

    use super::*;

    const REGION: Region = Region {
        left: 0,
        top: 0,
        width: 800,
        height: 600,
    };
    const USAGE: u32 = 0x0007_0004;

    #[derive(Debug, PartialEq)]
    enum Event {
        Input(Input),
        Text(String),
    }

    struct Recorder<'a>(&'a mut Vec<Event>);

    impl Injector for Recorder<'_> {
        fn send(&mut self, input: Input) -> Result<(), InputError> {
            self.0.push(Event::Input(input));
            Ok(())
        }

        fn insert_text(&mut self, text: &str) -> Result<(), InputError> {
            self.0.push(Event::Text(text.into()));
            Ok(())
        }
    }

    fn key(down: bool) -> Action {
        Action {
            code: USAGE,
            down,
            ..Action::simple(ActionKind::Key)
        }
    }

    fn edge(down: bool) -> Event {
        Event::Input(Input::Key { usage: USAGE, down })
    }

    #[test]
    fn lending_input_keeps_control_and_orders_clicks_and_keys_after_the_commit() {
        let mut events = Vec::new();
        let mut input = SessionInput::new(Some(Recorder(&mut events)));
        input.send(REGION, key(true)).unwrap();
        let worker = input.begin_text().unwrap();
        assert!(input.available());
        assert!(matches!(input.begin_text(), Err(Problem::Busy)));
        for x in 0..=256 {
            input
                .send(
                    REGION,
                    Action {
                        x,
                        ..Action::simple(ActionKind::Move)
                    },
                )
                .unwrap();
        }
        for down in [true, false] {
            input
                .send(
                    REGION,
                    Action {
                        code: 1,
                        down,
                        ..Action::simple(ActionKind::Button)
                    },
                )
                .unwrap();
        }
        input.send(REGION, key(true)).unwrap();
        input.send(REGION, key(false)).unwrap();
        let (lease, result) = worker.write("你好\u{1f30d}", || Ok(()));
        assert_eq!(result, Ok(()));
        input.finish_text(lease, 0, Some(REGION), || true).unwrap();
        drop(input);
        assert_eq!(
            events,
            [
                edge(true),
                edge(false),
                Event::Text("你好\u{1f30d}".into()),
                Event::Input(Input::Move { x: 3, y: 0 }),
                Event::Input(Input::Move { x: 0, y: 0 }),
                Event::Input(Input::Button {
                    button: 1,
                    down: true
                }),
                Event::Input(Input::Move { x: 0, y: 0 }),
                Event::Input(Input::Button {
                    button: 1,
                    down: false
                }),
                edge(true),
                edge(false),
            ]
        );
    }

    #[test]
    fn release_cancels_the_commit_and_clears_only_pre_release_actions() {
        let mut events = Vec::new();
        let mut input = SessionInput::new(Some(Recorder(&mut events)));
        let worker = input.begin_text().unwrap();
        input.send(REGION, key(true)).unwrap();
        input.release();
        let (lease, result) = worker.write("stale", || Ok(()));
        assert_eq!(result, Err(Problem::Changed));
        input
            .send(REGION, Action::simple(ActionKind::Wheel))
            .unwrap();
        input.finish_text(lease, 0, Some(REGION), || true).unwrap();
        drop(input);
        assert_eq!(
            events,
            [Event::Input(Input::Wheel {
                horizontal: 0,
                vertical: 0
            })]
        );
    }

    #[test]
    fn stale_generations_and_lost_authorization_never_replay_input() {
        let mut events = Vec::new();
        let mut input = SessionInput::new(Some(Recorder(&mut events)));
        for (generation, region) in [(1, Some(REGION)), (0, None)] {
            let worker = input.begin_text().unwrap();
            let (lease, _) = worker.write("a", || Ok(()));
            input.send(REGION, key(true)).unwrap();
            input
                .finish_text(lease, generation, region, || true)
                .unwrap();
        }
        let worker = input.begin_text().unwrap();
        let (lease, _) = worker.write("b", || Ok(()));
        input.send(REGION, key(true)).unwrap();
        input.send(REGION, key(true)).unwrap();
        let active = Cell::new(true);
        input
            .finish_text(lease, 0, Some(REGION), || active.replace(false))
            .unwrap();
        drop(input);
        assert_eq!(
            events,
            [
                Event::Text("a".into()),
                Event::Text("a".into()),
                Event::Text("b".into()),
                edge(true),
                edge(false),
            ]
        );
    }

    #[test]
    fn revocation_interrupts_long_unicode_writes_and_detached_workers_fail_closed() {
        let mut events = Vec::new();
        let mut input = SessionInput::new(Some(Recorder(&mut events)));
        let worker = input.begin_text().unwrap();
        let active = Cell::new(true);
        let prefix = "\u{1f30d}".repeat(TEXT_BATCH_CHARS);
        let (lease, result) = worker.write(&format!("{prefix}后续"), || {
            active
                .replace(false)
                .then_some(())
                .ok_or(Problem::Disconnected)
        });
        assert_eq!(result, Err(Problem::Disconnected));
        input.finish_text(lease, 0, Some(REGION), || false).unwrap();
        let worker = input.begin_text().unwrap();
        drop(input);
        let (_, result) = worker.write("stale", || Ok(()));
        assert_eq!(result, Err(Problem::Changed));
        assert_eq!(events, [Event::Text(prefix)]);
    }

    #[test]
    fn unsupported_text_preserves_control_but_denied_native_input_drops_it() {
        struct Denied;

        impl Injector for Denied {
            fn send(&mut self, _: Input) -> Result<(), InputError> {
                Err(InputError::Rejected)
            }
        }

        let mut input = SessionInput::new(Some(Denied));
        let worker = input.begin_text().unwrap();
        let (lease, result) = worker.write("中文", || Ok(()));
        assert_eq!(result, Err(Problem::Unsupported));
        input.finish_text(lease, 0, Some(REGION), || true).unwrap();
        assert!(input.available());

        let worker = input.begin_text().unwrap();
        input.send(REGION, key(true)).unwrap();
        let (lease, _) = worker.write("中文", || Ok(()));
        assert!(matches!(
            input.finish_text(lease, 0, Some(REGION), || true),
            Err(DispatchError::Unavailable)
        ));
        assert!(!input.available());
    }

    #[test]
    fn overflow_cancels_all_edges_and_lost_worker_disables_control() {
        let mut events = Vec::new();
        let mut input = SessionInput::new(Some(Recorder(&mut events)));
        let worker = input.begin_text().unwrap();
        for _ in 0..MAX_PENDING {
            input.send(REGION, key(true)).unwrap();
        }
        assert!(matches!(
            input.send(REGION, key(false)),
            Err(DispatchError::Overflow)
        ));
        let (lease, result) = worker.write("stale", || Ok(()));
        assert_eq!(result, Err(Problem::Changed));
        input.finish_text(lease, 0, Some(REGION), || true).unwrap();
        drop(input.begin_text().unwrap());
        assert!(matches!(
            input.finish_text(None, 0, Some(REGION), || true),
            Err(DispatchError::Unavailable)
        ));
        assert!(!input.available());
        drop(input);
        assert!(events.is_empty());
    }
}
