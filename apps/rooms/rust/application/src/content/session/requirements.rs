//! The workspace permissions each command needs. They are only one check:
//! `Dispatch::targets` selects the exact held capabilities a command acts on,
//! and a name or resource ID never stands in for one.
use crate::{
	content::permissions::Permission,
	room::profile::MemberKind,
	session::command::{Command, Effect, Route, results},
};
use Permission::*;

/// What an access needs to carry a saved introduction of `kind` to its room.
/// Any access that speaks as the member may carry one that says bot, because
/// `DeclareBot` lets such an access say so. Every other kind is the owner's.
pub const fn room_profile(kind: MemberKind) -> Permission {
	match kind {
		MemberKind::Bot => InteractWorkspace,
		MemberKind::Undeclared | MemberKind::Person | MemberKind::Assisted => ReplaceWorkspace,
	}
}

/// Exhaustive over the same enums used by Route::parse.
pub const fn command(route: Route) -> &'static [Permission] {
	match route {
		Route::Workspace(command) => match command {
			Command::SetRoomProfile => &[ReplaceWorkspace],
			Command::ClearWorkspace => &[ReplaceWorkspace, ManageCustody],
			Command::SetDraft
			| Command::Select
			| Command::SetStanding
			| Command::ChooseDirectoryNickname
			| Command::ChooseHomeDirectory
			| Command::SetDirectoryStanding
			| Command::SetRoomAudience
			| Command::DeclareBot
			| Command::SetRoomStanding
			| Command::SetEffectiveStanding
			| Command::SetIgnoredNames
			| Command::SetIgnoredName
			| Command::ChooseHistoryRetention
			| Command::ChooseConnection
			| Command::DismissInvitation
			| Command::LeaveDirectory
			| Command::LeaveConversation
			| Command::CloseDirect => &[InteractWorkspace],
			Command::JoinDirectory | Command::SetDirectoryNick => &[InteractWorkspace],
			Command::JoinRoom => &[InteractWorkspace],
			Command::StartDirect => &[InteractWorkspace],
			Command::OpenDirect => &[InteractWorkspace],
			Command::AcceptInvitation => &[InteractWorkspace, ManageCustody],
			Command::ReceiveRoomLinkInvitation => &[InteractWorkspace, ManageCustody],
			Command::PublishPeeredRoom => &[InteractWorkspace, UseOperations],
			Command::RevokePeeredRoom => &[InteractWorkspace],
			Command::ReplaceOperationsCapabilities
			| Command::ReplaceOperationsBundle
			| Command::SelectArchive
			| Command::DropRoomModerator
			| Command::DropRoomManager => &[InteractWorkspace, ManageCustody],
			Command::SubmitRoomBridgeForm => &[InteractWorkspace],
		},
		Route::Result(command) => match command {
			results::Command::TakeRoomLink
			| results::Command::TakeRoomModerator
			| results::Command::TakeRoomManager => &[InteractWorkspace, ManageCustody],
			results::Command::EnsureRoomLink => &[InteractWorkspace, ManageCustody],
			results::Command::OpenManagedRoom => &[InteractWorkspace, ManageCustody],
		},
		Route::Effect(effect) => match effect {
			Effect::EnterRoom => &[InteractWorkspace],
			Effect::OfferRoom => &[InteractWorkspace],
			Effect::ShareArchiveHistory => &[InteractWorkspace, ReadArchive, ReadFile],
			Effect::OfferDurableArchive => &[InteractWorkspace],
			Effect::RevokeIssuedArchiveShare => &[InteractWorkspace],
			Effect::SetRoomSubject => &[InteractWorkspace],
			Effect::SetRoomAway => &[InteractWorkspace],
			// The seat asks `room_profile` of the kind the effect carries.
			Effect::ApplyRoomProfile => &[InteractWorkspace],
			Effect::RetireRoomMembership => &[InteractWorkspace],
			Effect::KickRoomMember => &[InteractWorkspace],
			Effect::IssueRoomModerator => &[InteractWorkspace, ManageCustody],
			Effect::RecoverRoomManager => &[InteractWorkspace, UseOperations, ManageCustody, ReplaceWorkspace],
			Effect::Say => &[InteractWorkspace],
			Effect::DirectReady => &[InteractWorkspace],
			Effect::OfferDirectInbox => &[InteractWorkspace],
			Effect::EditLine => &[InteractWorkspace],
			Effect::WithdrawLine => &[InteractWorkspace],
			Effect::RevokeManagedRoomAuthority => &[InteractWorkspace],
			Effect::UnregisterManagedRoom => &[InteractWorkspace],
			Effect::SetManagedRoomPolicy => &[InteractWorkspace],
			Effect::Operator | Effect::Operations => &[InteractWorkspace, UseOperations],
		},
	}
}
