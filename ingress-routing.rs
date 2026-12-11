//! Independent 09ju byte oracle. The only children are a local environment
//! launcher and two recording scripts; neither socket string is a listener.

use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use communication_emission::{
    Deliver_Data, Delivering_Data, FlowSocket, FlowSocketVariable, IngressRouting,
    ReferencedIngress, RoutingIngress as _, Writing,
};
use meta_signal_communication_nexus::{FlowProgram, Program};
use signal_communication_nexus::{
    Domain, Faculty, MatrixThread, MessageReference, ReplyTo, Role, Subject, Text, ThreadRoom,
    ThreadRoot,
};
use translator_contract::{Bounds, Emittable as _, OutputLimit, Timeout};

static RECORDERS: AtomicUsize = AtomicUsize::new(0);

fn faculty(role: &str, domain: &str) -> Faculty {
    Faculty {
        role: Role(role.into()),
        domain: Domain(domain.into()),
    }
}

fn direction() -> Faculty {
    faculty("Direction", "System")
}

fn matrix_thread(root: &str, reply: &str) -> MatrixThread {
    MatrixThread {
        thread_room: ThreadRoom("!archive:example.invalid".into()),
        thread_root: ThreadRoot(root.into()),
        reply_to: ReplyTo(reply.into()),
    }
}

fn shell_word(path: &Path) -> String {
    format!("'{}'", path.to_str().unwrap().replace('\'', "'\\''"))
}

enum ChildAnswer {
    Admitted,
    Refused,
    NoReceipt,
}

impl ChildAnswer {
    fn body(&self) -> &'static str {
        match self {
            Self::Admitted => "printf '%s\\n' 'SendAccepted.{ test 1 Queued }'",
            Self::Refused => "printf '%s\\n' 'SendRefused.Unresolved'",
            Self::NoReceipt => ":",
        }
    }
}

struct Child {
    file: PathBuf,
    destination: FlowSocket,
    records: PathBuf,
}

impl Child {
    fn recording(directory: &Path, name: &str, answer: ChildAnswer) -> Self {
        let file = directory.join(name);
        let records = directory.join(format!("{name}.argv"));
        let socket = directory.join(format!("{name}.sock"));
        let shell = std::env::var("COMMUNICATION_RECORDING_SHELL").expect("see check-ingress.sh");
        let source = format!(
            "#!{shell}\nset -eu\nprintf '%s\\0' \"$#\" \"$FLOW_SOCKET\" \"$@\" >> {}\n{}\n",
            shell_word(&records),
            answer.body(),
        );
        fs::write(&file, source).unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o700)).unwrap();
        Self {
            file,
            destination: FlowSocket(socket.into_os_string().into_string().unwrap()),
            records,
        }
    }

    fn program(&self) -> FlowProgram {
        FlowProgram(self.file.to_str().unwrap().into())
    }

    /// The child has received exactly this many invocations, each getting
    /// exactly one argument and the matching ordinary socket in its environment.
    fn assert_quick_readback(&self, requests: &[&str]) {
        let actual = match fs::read(&self.records) {
            Ok(actual) => actual,
            Err(error) if error.kind() == ErrorKind::NotFound => Vec::new(),
            Err(error) => panic!("record read: {error}"),
        };
        let expected: Vec<u8> = requests
            .iter()
            .flat_map(|request| {
                let destination = &self.destination.0;
                format!("1\0{destination}\0{request}\0").into_bytes()
            })
            .collect();
        assert_eq!(
            String::from_utf8(actual).unwrap(),
            String::from_utf8(expected).unwrap(),
            "child {:?}",
            self.file,
        );
    }
}

struct RecordingChildren {
    directory: PathBuf,
    incumbent: Child,
    receiver: Child,
    routing: IngressRouting,
}

impl RecordingChildren {
    fn new(incumbent_answer: ChildAnswer, receiver_answer: ChildAnswer) -> Self {
        let directory = std::env::temp_dir().join(format!(
            "communication-recording-{}-{}",
            std::process::id(),
            RECORDERS.fetch_add(1, Ordering::Relaxed),
        ));
        fs::create_dir(&directory).unwrap();
        let incumbent = Child::recording(&directory, "incumbent", incumbent_answer);
        let receiver = Child::recording(&directory, "receiver", receiver_answer);
        let program = std::env::var("COMMUNICATION_RECORDING_ENV").expect("see check-ingress.sh");
        let routing = IngressRouting {
            program: Program(program),
            flow_socket_variable: FlowSocketVariable("FLOW_SOCKET".into()),
            flow_socket: incumbent.destination.clone(),
            referenced_ingress: ReferencedIngress {
                faculty: direction(),
                flow_program: receiver.program(),
                flow_socket: receiver.destination.clone(),
            },
        };
        Self {
            directory,
            incumbent,
            receiver,
            routing,
        }
    }

    fn hear(
        &self,
        faculty: Faculty,
        thread: MatrixThread,
        writing: Writing,
        subject: &str,
        text: &str,
    ) -> Delivering_Data {
        let (located_flow, delivery_context) =
            self.routing
                .delivery_route(&faculty, &self.incumbent.program(), thread);
        Deliver_Data {
            located_flow,
            delivery_context,
            faculty,
            subject: Subject(subject.into()),
            text: Text(text.into()),
            message_reference: MessageReference("m01ab23cd".into()),
            writing,
            bounds: Bounds {
                timeout: Timeout(5_000),
                output_limit: OutputLimit(65_536),
            },
        }
        .emit()
    }
}

impl Drop for RecordingChildren {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.directory);
    }
}

#[test]
fn direction_only_is_short_on_its_distinct_child_and_socket() {
    let fixture = RecordingChildren::new(ChildAnswer::Admitted, ChildAnswer::Admitted);
    assert!(matches!(
        fixture.hear(
            direction(),
            matrix_thread("$private_root", "$private_child"),
            Writing::Written,
            "The «reset» rule",
            "Café «merci».\nSecond line."
        ),
        Delivering_Data::Delivered
    ));
    assert!(matches!(
        fixture.hear(
            direction(),
            matrix_thread("$private_root", "$private_child"),
            Writing::Edited,
            "",
            "One } and » stays."
        ),
        Delivering_Data::Delivered
    ));

    fixture.incumbent.assert_quick_readback(&[]);
    fixture.receiver.assert_quick_readback(&[
        "Send.{ { Direction System } Living.{ «MatrixMessage.{ m01ab23cd «The «reset» rule» }» «Café «merci».\nSecond line.» } }",
        r"Send.{ { Direction System } Living.{ «MatrixMessageEdit.{ m01ab23cd «» }» «One } and \» stays.» } }",
    ]);
}

#[test]
fn other_faculties_keep_exact_legacy_matrix_thread_and_edit_bytes() {
    let fixture = RecordingChildren::new(ChildAnswer::Admitted, ChildAnswer::Admitted);
    assert!(matches!(
        fixture.hear(
            faculty("Code", "System"),
            matrix_thread("$old_root", "$old_root"),
            Writing::Written,
            "The «reset» rule",
            "Café «merci».\nSecond line."
        ),
        Delivering_Data::Delivered
    ));
    assert!(matches!(
        fixture.hear(
            faculty("Direction", "Other"),
            matrix_thread("$old_root", "$old_child"),
            Writing::Edited,
            "",
            "One } and » stays."
        ),
        Delivering_Data::Delivered
    ));

    fixture.receiver.assert_quick_readback(&[]);
    fixture.incumbent.assert_quick_readback(&[
        "Send.{ { Code System } Living.{ «MatrixThread.{ { !archive:example.invalid $old_root $old_root } «The «reset» rule» }» «Café «merci».\nSecond line.» } }",
        r"Send.{ { Direction Other } Living.{ «MatrixEdit.{ { !archive:example.invalid $old_root $old_child } «» }» «One } and \» stays.» } }",
    ]);
}

#[test]
fn refusal_or_missing_receipt_never_calls_selected_or_alternate_child_twice() {
    const SHORT: &str = "Send.{ { Direction System } Living.{ «MatrixMessage.{ m01ab23cd «Subject words» }» «No second call.» } }";
    const LEGACY: &str = "Send.{ { Code System } Living.{ «MatrixThread.{ { !archive:example.invalid $old_root $old_child } «Subject words» }» «No second call.» } }";

    for (incumbent, receiver) in [
        (ChildAnswer::Refused, ChildAnswer::NoReceipt),
        (ChildAnswer::NoReceipt, ChildAnswer::Refused),
    ] {
        let fixture = RecordingChildren::new(incumbent, receiver);
        assert!(matches!(
            fixture.hear(
                direction(),
                matrix_thread("$old_root", "$old_child"),
                Writing::Written,
                "Subject words",
                "No second call."
            ),
            Delivering_Data::Undelivered(_)
        ));
        fixture.incumbent.assert_quick_readback(&[]);
        fixture.receiver.assert_quick_readback(&[SHORT]);

        assert!(matches!(
            fixture.hear(
                faculty("Code", "System"),
                matrix_thread("$old_root", "$old_child"),
                Writing::Written,
                "Subject words",
                "No second call."
            ),
            Delivering_Data::Undelivered(_)
        ));
        fixture.incumbent.assert_quick_readback(&[LEGACY]);
        fixture.receiver.assert_quick_readback(&[SHORT]);
    }
}
