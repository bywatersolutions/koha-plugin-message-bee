#!/usr/bin/perl

# This file is part of Koha.
#
# Koha is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# Koha is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use Test::More tests => 28;
use Test::MockModule;

use File::Slurp qw( read_file write_file );
use File::Temp  qw( tempdir );
use JSON        qw( decode_json );

use C4::Context;
use Koha::CirculationRules;
use Koha::Database;
use Koha::Encryption;
use Koha::File::Transport::SFTP;
use Koha::File::Transports;
use Koha::Logger;
use Koha::Plugin::Com::ByWaterSolutions::MessageBee;

use t::lib::TestBuilder;
use t::lib::Mocks;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

# Koha::File::Transport::store() enqueues a TestTransport background job
# whenever connection-relevant columns change. Stub it out so tests do
# not try to push real jobs at the queue.
my $bg_mock = Test::MockModule->new('Koha::BackgroundJob::TestTransport');
$bg_mock->mock( enqueue => sub { 1 } );

# Koha::File::Transport::SFTP::_locate_key_file reads C4::Context's
# upload_path. Point it at a temp dir so password auth is used (no key
# file present) and the SFTP class does not blow up looking for one.
my $upload_path = tempdir( CLEANUP => 1 );
t::lib::Mocks::mock_config( 'upload_path', $upload_path );

sub _new_transport {
    my (%args) = @_;

    # TestBuilder->build_object inserts directly via DBIC and does not
    # call Koha::File::Transport->store, so the password is not
    # encrypted on the way in. Pre-encrypt it so plain_text_password()
    # can decrypt it during connect().
    my $encrypted = Koha::Encryption->new->encrypt_hex( $args{password} // 'testpw' );

    return $builder->build_object(
        {
            class => 'Koha::File::Transports',
            value => {
                name             => $args{name}             // 'MessageBee Test',
                transport        => 'sftp',
                host             => $args{host}             // '192.0.2.1',
                port             => $args{port}             // 22,
                user_name        => $args{user_name}        // 'testuser',
                password         => $encrypted,
                key_file         => undef,
                auth_mode        => 'password',
                upload_directory => $args{upload_directory} // 'cust2unique',
            },
        }
    );
}

sub _new_plugin {
    my (%args) = @_;
    my $plugin = Koha::Plugin::Com::ByWaterSolutions::MessageBee->new(
        { enable_plugins => 1 }
    );
    my $transport = $args{transport} || _new_transport();
    $plugin->store_data(
        {
            file_transport_id => $transport->id,
            ( exists $args{archive_dir} ? ( archive_dir => $args{archive_dir} ) : () ),
        }
    );
    return $plugin;
}

sub _enqueue_message {
    my (%args) = @_;
    my $immediate = $args{immediate} ? "messagebee_immediate: yes\n" : '';
    return $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => "messagebee: yes\n${immediate}foo: bar\n",
                message_transport_type => 'email',
                letter_code            => 'MBTEST',
            },
        }
    );
}

sub _new_logger {
    return Koha::Logger->get( { interface => 'plugin', category => 'MessageBee', prefix => 0 } );
}

# Set up a Net::SFTP::Foreign mock that simulates a working SFTP session.
# Tests can override individual methods as needed.
sub _mock_sftp_success {
    my $put_count = 0;
    my $sftp_mock = Test::MockModule->new('Net::SFTP::Foreign');
    $sftp_mock->mock(
        new => sub {
            my $class = shift;
            return bless { _err => undef, _cwd => '/' }, $class;
        }
    );
    $sftp_mock->mock( error      => sub { $_[0]->{_err} } );
    $sftp_mock->mock( status     => sub { 0 } );
    $sftp_mock->mock( cwd        => sub { $_[0]->{_cwd} } );
    $sftp_mock->mock( setcwd     => sub { $_[0]->{_cwd} = $_[1]; 1 } );
    $sftp_mock->mock( put        => sub { $put_count++; return 1 } );
    $sftp_mock->mock( disconnect => sub { 1 } );
    $sftp_mock->mock( abort      => sub { 1 } );
    return ( $sftp_mock, \$put_count );
}

subtest 'before_send_messages writes payload to pending spool' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    local $0 = '/some/cgi-script.pl';
    my $msg = _enqueue_message();
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    $msg->discard_changes;
    is( $msg->status, 'sent', 'message marked sent' );

    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 1, 'one file written to pending spool' );
    like( read_file( $pending[0] ), qr/"messages":/, 'pending payload contains messages array' );

    my @archive = grep { !/pending/ } glob("$archive_dir/*.json");
    cmp_ok( scalar @archive, '>=', 1, 'audit copy written to archive_dir' );

    $schema->storage->txn_rollback;
};

subtest 'request context, no immediate flag, does not upload' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my ( $sync, $async ) = ( 0, 0 );
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { $sync++ };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { $async++ };

    local $0 = '/some/cgi-script.pl';
    my $msg = _enqueue_message( immediate => 0 );
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    is( $sync,  0, '_upload_pending not called in request context' );
    is( $async, 0, '_async_upload not called when no immediate flag is set' );
    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 1, 'file still queued in pending spool for next cron tick' );

    $schema->storage->txn_rollback;
};

subtest 'request context, immediate flag, fires async upload' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my ( $sync, $async ) = ( 0, 0 );
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { $sync++ };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { $async++ };

    local $0 = '/some/cgi-script.pl';
    my $msg = _enqueue_message( immediate => 1 );
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    is( $sync,  0, '_upload_pending not called directly in request context' );
    is( $async, 1, '_async_upload called once when an immediate-flagged message is in the batch' );

    $schema->storage->txn_rollback;
};

subtest 'cron context drains the spool synchronously' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my ( $sync, $async ) = ( 0, 0 );
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { $sync++ };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { $async++ };

    # Plugin detects cron context by checking $0 ends with process_message_queue.pl.
    local $0 = '/kohadevbox/koha/misc/cronjobs/process_message_queue.pl';
    my $msg = _enqueue_message( immediate => 1 );
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    is( $sync,  1, '_upload_pending called once in cron context' );
    is( $async, 0, '_async_upload not called in cron context, even with immediate flag' );

    $schema->storage->txn_rollback;
};

subtest '_upload_pending uploads each file and removes it on success' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;

    my $pending_dir = tempdir( CLEANUP => 1 );
    write_file( "$pending_dir/file_a.json", '{"messages":[]}' );
    write_file( "$pending_dir/file_b.json", '{"messages":[]}' );

    my ( $sftp_mock, $put_count_ref ) = _mock_sftp_success();

    my $plugin = _new_plugin();
    $plugin->_upload_pending( $pending_dir, $pending_dir, _new_logger() );

    is( $$put_count_ref, 2, 'put called once per pending file' );
    ok( !-e "$pending_dir/file_a.json", 'file_a removed after successful upload' );
    ok( !-e "$pending_dir/file_b.json", 'file_b removed after successful upload' );

    $schema->storage->txn_rollback;
};

subtest '_upload_pending leaves a failed file in the spool and continues' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;

    my $pending_dir = tempdir( CLEANUP => 1 );
    write_file( "$pending_dir/good.json", '{}' );
    write_file( "$pending_dir/bad.json",  '{}' );

    my ( $sftp_mock ) = _mock_sftp_success();
    $sftp_mock->mock(
        put => sub {
            my ( $self, $local, $remote ) = @_;
            if ( $remote eq 'bad.json' ) {
                $self->{_err} = 'simulated put failure';
                return;
            }
            return 1;
        }
    );

    my $plugin = _new_plugin();
    $plugin->_upload_pending( $pending_dir, $pending_dir, _new_logger() );

    ok( !-e "$pending_dir/good.json", 'successful upload removed from spool' );
    ok( -e "$pending_dir/bad.json",   'failed upload left in spool for retry' );

    $schema->storage->txn_rollback;
};

subtest '_upload_pending bails when the SFTP connection cannot be established' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;

    my $pending_dir = tempdir( CLEANUP => 1 );
    write_file( "$pending_dir/a.json", '{}' );

    # Net::SFTP::Foreign->new returning an object whose ->error is set
    # is how the underlying transport reports a connect failure.
    my $put_count = 0;
    my $sftp_mock = Test::MockModule->new('Net::SFTP::Foreign');
    $sftp_mock->mock(
        new => sub {
            my $class = shift;
            return bless { _err => 'connection refused', _cwd => '/' }, $class;
        }
    );
    $sftp_mock->mock( error      => sub { $_[0]->{_err} } );
    $sftp_mock->mock( status     => sub { 1 } );
    $sftp_mock->mock( cwd        => sub { '/' } );
    $sftp_mock->mock( setcwd     => sub { 1 } );
    $sftp_mock->mock( put        => sub { $put_count++; return 1 } );
    $sftp_mock->mock( disconnect => sub { 1 } );
    $sftp_mock->mock( abort      => sub { 1 } );

    my $plugin = _new_plugin();
    $plugin->_upload_pending( $pending_dir, $pending_dir, _new_logger() );

    is( $put_count, 0, 'no put attempted when connect fails' );
    ok( -e "$pending_dir/a.json", 'file left in spool after connect failure' );

    $schema->storage->txn_rollback;
};

subtest 'test_mode short-circuits the spool write and DB updates' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my ( $sync, $async ) = ( 0, 0 );
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { $sync++ };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { $async++ };

    local $ENV{MESSAGEBEE_TEST_MODE} = 1;
    local $0 = '/some/cgi-script.pl';
    my $msg = _enqueue_message();
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    $msg->discard_changes;
    is( $msg->status, 'pending', 'message status unchanged in test mode' );
    is( $sync,        0,         '_upload_pending not called in test mode' );
    is( $async,       0,         '_async_upload not called in test mode' );

    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 0, 'no file written to pending spool in test mode' );

    my @archive = grep { !/pending/ } glob("$archive_dir/*.json");
    cmp_ok( scalar @archive, '>=', 1, 'audit copy still written to archive_dir in test mode' );

    $schema->storage->txn_rollback;
};

subtest 'mixed batch with one immediate message fires async upload for the whole batch' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $async = 0;
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { $async++ };

    _enqueue_message( immediate => 0 );
    _enqueue_message( immediate => 1 );

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { type => ['email'], letter_code => ['MBTEST'] } );

    is( $async, 1, '_async_upload called once for the whole batch when any message is immediate' );

    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 1, 'a single combined payload was queued' );

    $schema->storage->txn_rollback;
};

subtest 'non-ASCII content is sent and unparseable YAML is marked failed' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    my %content = (
        latin1  => "messagebee: yes\nfoo: bar\n\n#Title:The Pumpkin Spice Caf\x{e9} /\n",
        wide    => "messagebee: yes\nfoo: bar\n\n#Title:\x{14c}kami \x{6771}\x{4eac} /\n",
        invalid => "messagebee: yes\nfoo: [unclosed\n",
    );

    # "\x{e9}" alone is stored as a single native byte, which DBD::mysql would
    # send as-is (invalid UTF-8). Upgrade so every value is a character string,
    # as it would be when read back from the database.
    utf8::upgrade($_) for values %content;
    my %msg = map {
        $_ => $builder->build_object(
            {
                class => 'Koha::Notice::Messages',
                value => {
                    status                 => 'pending',
                    content                => $content{$_},
                    message_transport_type => 'email',
                    letter_code            => 'MBTEST',
                },
            }
        )
    } keys %content;

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { type => ['email'], letter_code => ['MBTEST'] } );

    $_->discard_changes for values %msg;

    is( $msg{latin1}->status,  'sent',   'message with a Latin-1 range character is sent' );
    is( $msg{wide}->status,    'sent',   'message with characters above Latin-1 is sent' );
    is( $msg{invalid}->status, 'failed', 'message with unparseable YAML is marked failed' );
    like( $msg{invalid}->failure_code, qr/^YAML PARSE ERROR: /, 'failure code records the YAML error' );
    unlike( $msg{invalid}->failure_code, qr/\n/, 'failure code is a single line' );

    $schema->storage->txn_rollback;
};

subtest 'messages without a messagebee: yes tag are excluded from the batch' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    # An untagged message sharing letter_code and transport with a tagged one.
    my $untagged = $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => "subject: hello\nbody: world\n",
                message_transport_type => 'email',
                letter_code            => 'MBTEST',
            },
        }
    );
    my $tagged = _enqueue_message();

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { type => ['email'], letter_code => ['MBTEST'] } );

    $tagged->discard_changes;
    $untagged->discard_changes;

    is( $tagged->status,   'sent',    'tagged message was processed' );
    is( $untagged->status, 'pending', 'untagged message was not touched' );

    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 1, 'only one batch file queued' );

    $schema->storage->txn_rollback;
};

subtest 'skip_odue_if_other_if_sms_or_email drops phone overdues for patrons with an email or sms number' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );
    $plugin->store_data( { skip_odue_if_other_if_sms_or_email => 1 } );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    # The skip only applies to letter codes found in the overdue rules, which live in circulation_rules since Koha 26.06
    if ( C4::Context->preference('Version') >= 26.0600022 ) {
        $builder->build_object(
            {
                class => 'Koha::CirculationRules',
                value => {
                    branchcode   => undef,
                    categorycode => undef,
                    itemtype     => undef,
                    rule_name    => 'overdue_1_notice',
                    rule_value   => 'MBODUE',
                },
            }
        );
    } else {
        $builder->build( { source => 'Overduerule', value => { letter1 => 'MBODUE' } } );
    }

    my $with_email = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { email => 'patron@example.com', smsalertnumber => undef },
        }
    );
    my $phone_only = $builder->build_object(
        {
            class => 'Koha::Patrons',
            value => { email => undef, emailpro => undef, B_email => undef, smsalertnumber => undef },
        }
    );

    my @messages;
    for my $patron ( $with_email, $phone_only ) {
        my $checkout = $builder->build_object(
            {
                class => 'Koha::Checkouts',
                value => {
                    borrowernumber => $patron->borrowernumber,
                    itemnumber     => $builder->build_sample_item->itemnumber,
                },
            }
        );
        push @messages, $builder->build_object(
            {
                class => 'Koha::Notice::Messages',
                value => {
                    borrowernumber         => $patron->borrowernumber,
                    status                 => 'pending',
                    content                => "messagebee: yes\ncheckouts: " . $checkout->issue_id . ",\n",
                    message_transport_type => 'phone',
                    letter_code            => 'MBODUE',
                },
            }
        );
    }

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { type => ['phone'], letter_code => ['MBODUE'] } );

    $_->discard_changes for @messages;
    is( $messages[0]->status, 'deleted', 'overdue for the patron with an email address is skipped' );
    like(
        $messages[0]->failure_code, qr/overdue phone notice skipped/,
        'skipped message records why it was skipped'
    );
    is( $messages[1]->status, 'sent',    'overdue for the phone-only patron is sent' );

    my @pending = glob("$archive_dir/pending/*.json");
    my $payload = decode_json( read_file( $pending[0] ) );
    is( scalar @{ $payload->{messages} }, 1, 'only the unskipped message is in the payload' );
    is(
        $payload->{messages}->[0]->{patron}->{borrowernumber},
        $phone_only->borrowernumber, 'payload carries the phone-only patron'
    );

    $schema->storage->txn_rollback;
};

subtest 'upgrade migrates legacy host, username, and password into a Koha::File::Transport' => sub {
    plan tests => 7;
    $schema->storage->txn_begin;

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::MessageBee->new( { enable_plugins => 1 } );
    $plugin->store_data(
        {
            host              => 'sftp.example.com',
            username          => 'olduser',
            password          => Koha::Encryption->new->encrypt_hex('oldpass'),
            file_transport_id => undef,
        }
    );

    is( $plugin->retrieve_data('file_transport_id'), undef, 'no file_transport_id before upgrade' );

    $plugin->upgrade;

    my $id = $plugin->retrieve_data('file_transport_id');
    ok( $id, 'file_transport_id is set after upgrade' );

    my $transport = Koha::File::Transports->find($id);
    ok( $transport, 'a Koha::File::Transport row exists' );
    is( $transport->host,      'sftp.example.com', 'host migrated' );
    is( $transport->user_name, 'olduser',          'user_name migrated' );
    is(
        Koha::Encryption->new->decrypt_hex( $transport->password ),
        'oldpass',
        'password migrated and re-encrypted by File::Transport store'
    );

    # Re-running upgrade should not create a second transport.
    $plugin->upgrade;
    is( $plugin->retrieve_data('file_transport_id'), $id, 'upgrade is idempotent' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: checkout notice emits the documented json_structure_version 3 shape' => sub {
    plan tests => 19;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    # A realistic checkout fixture: patron + item (biblio, biblioitem,
    # itemtype) + the issue linking them. This drives the same data
    # assembly path 3.x used, so the emitted JSON is the cross-version
    # contract this test pins.
    my $patron   = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item     = $builder->build_sample_item;
    my $checkout = $builder->build_object(
        {
            class => 'Koha::Checkouts',
            value => {
                borrowernumber => $patron->borrowernumber,
                itemnumber     => $item->itemnumber,
            },
        }
    );

    my $msg = $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => "messagebee: yes\ncheckout: " . $checkout->issue_id . "\n",
                message_transport_type => 'email',
                letter_code            => 'MBTEST',
            },
        }
    );

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    my @pending = glob("$archive_dir/pending/*.json");
    is( scalar @pending, 1, 'one payload written to the spool' );

    my $payload = decode_json( read_file( $pending[0] ) );

    # Top-level envelope MessageBee depends on.
    is( $payload->{json_structure_version}, '3',     'json_structure_version is 3' );
    ok( $payload->{messagebee_plugin_version}, 'messagebee_plugin_version is present' );
    is( ref $payload->{messages}, 'ARRAY', 'messages is an array' );
    is( scalar @{ $payload->{messages} }, 1, 'exactly one message in the batch' );

    my $m = $payload->{messages}->[0];

    # Patron block: present, scrubbed, with the derived account_balance.
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron borrowernumber matches' );
    ok( !exists $m->{patron}->{password},       'patron password scrubbed out' );
    ok( !exists $m->{patron}->{borrowernotes},  'patron borrowernotes scrubbed out' );
    ok( exists $m->{patron}->{account_balance}, 'patron account_balance added' );

    # Message block: present and scrubbed.
    is( $m->{message}->{letter_code}, 'MBTEST', 'message letter_code preserved' );
    ok( !exists $m->{message}->{content},  'message content scrubbed out' );
    ok( !exists $m->{message}->{metadata}, 'message metadata scrubbed out' );

    # Issuing library.
    ok( $m->{library}->{branchcode}, 'issuing library present' );

    # Checkout sub-structure with its nested item/biblio entities.
    is( ref $m->{checkouts}, 'ARRAY', 'checkouts is an array' );
    is( scalar @{ $m->{checkouts} }, 1, 'one checkout in the payload' );

    my $co = $m->{checkouts}->[0];
    is( $co->{checkout}->{issue_id}, $checkout->issue_id, 'checkout issue_id matches' );
    is( $co->{item}->{itemnumber},   $item->itemnumber,   'item itemnumber matches' );
    ok( !exists $co->{biblio}->{abstract},     'biblio abstract scrubbed out' );
    ok( $co->{biblioitem} && $co->{itemtype}, 'biblioitem and itemtype present' );

    $schema->storage->txn_rollback;
};

# Read back the single payload the plugin spools for a notice whose YAML
# content is $content, running in plain request context (uploads stubbed).
sub _payload_for {
    my ( $plugin, $archive_dir, $content ) = @_;

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    my $msg = $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => $content,
                message_transport_type => 'email',
                letter_code            => 'MBTEST',
            },
        }
    );

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { message_id => $msg->message_id, type => ['email'] } );

    my @pending = glob("$archive_dir/pending/*.json");
    return ( decode_json( read_file( $pending[0] ) ), scalar @pending );
}

subtest 'payload parity: single hold notice (hold:) emits a holds array entry' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item   = $builder->build_sample_item;
    my $hold   = $builder->build_object(
        {
            class => 'Koha::Holds',
            value => {
                borrowernumber => $patron->borrowernumber,
                biblionumber   => $item->biblionumber,
                itemnumber     => $item->itemnumber,
            },
        }
    );

    my ( $payload, $count ) = _payload_for( $plugin, $archive_dir, "messagebee: yes\nhold: " . $hold->reserve_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $h = $payload->{messages}->[0]->{holds};
    is( ref $h, 'ARRAY', 'holds is an array' );
    is( scalar @{$h}, 1, 'one hold in the payload' );

    my $sub = $h->[0];
    is( $sub->{hold}->{reserve_id},        $hold->reserve_id, 'hold reserve_id matches' );
    ok( $sub->{pickup_library}->{branchcode}, 'pickup_library present' );
    ok( !exists $sub->{biblio}->{abstract},   'biblio abstract scrubbed out' );
    ok( $sub->{biblioitem},                   'biblioitem present' );
    is( $sub->{item}->{itemnumber}, $item->itemnumber, 'item itemnumber matches' );
    ok( $sub->{itemtype}, 'itemtype present' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: multi-hold notice (holds:) emits one entry per id' => sub {
    plan tests => 6;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my @holds;
    for ( 1 .. 2 ) {
        my $item = $builder->build_sample_item;
        push @holds, $builder->build_object(
            {
                class => 'Koha::Holds',
                value => {
                    borrowernumber => $patron->borrowernumber,
                    biblionumber   => $item->biblionumber,
                    itemnumber     => $item->itemnumber,
                },
            }
        );
    }
    my $ids = join( ',', map { $_->reserve_id } @holds );

    my ( $payload, $count ) = _payload_for( $plugin, $archive_dir, "messagebee: yes\nholds: $ids\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $h = $payload->{messages}->[0]->{holds};
    is( ref $h, 'ARRAY', 'holds is an array' );
    is( scalar @{$h}, 2, 'two holds in the payload' );

    is_deeply(
        [ sort map { $_->{hold}->{reserve_id} } @{$h} ],
        [ sort map { $_->reserve_id } @holds ],
        'both reserve_ids present'
    );
    ok( ( !grep { exists $_->{biblio}->{abstract} } @{$h} ), 'no biblio abstract in any entry' );
    ok( ( !grep { !$_->{item} || !$_->{itemtype} } @{$h} ),  'every entry has item and itemtype' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: old_hold notice keeps its (quirky) nested holds structure' => sub {
    plan tests => 7;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron = $builder->build_object( { class => 'Koha::Patrons' } );
    my $item   = $builder->build_sample_item;
    my $hold   = $builder->build_object(
        {
            class => 'Koha::Old::Holds',
            value => {
                borrowernumber => $patron->borrowernumber,
                biblionumber   => $item->biblionumber,
                itemnumber     => $item->itemnumber,
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\nold_hold: " . $hold->reserve_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $h = $payload->{messages}->[0]->{holds};
    is( ref $h, 'ARRAY', 'holds is an array' );
    is( scalar @{$h}, 1, 'one entry in the payload' );

    my $sub = $h->[0];

    # NOTE: old_hold nests the hold under a 'holds' array key, unlike the
    # 'hold'/'holds' branches which use a singular 'hold' key. Pinning the
    # actual 3.x behaviour here so any change to it is caught.
    is( ref $sub->{holds}, 'ARRAY', 'old_hold nests the row under a holds array key' );
    is( $sub->{holds}->[0]->{reserve_id}, $hold->reserve_id, 'old hold reserve_id matches' );
    ok( $sub->{pickup_library},             'pickup_library present' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: suggestion notice (suggestion:) emits a suggestions array entry' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron     = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library    = $builder->build_object( { class => 'Koha::Libraries' } );
    my $biblio     = $builder->build_sample_biblio;
    my $suggestion = $builder->build_object(
        {
            class => 'Koha::Suggestions',
            value => {
                suggestedby  => $patron->borrowernumber,
                biblionumber => $biblio->biblionumber,
                branchcode   => $library->branchcode,
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\nsuggestion: " . $suggestion->suggestionid . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the suggester' );

    my $s = $m->{suggestions};
    is( ref $s, 'ARRAY', 'suggestions is an array' );
    is( scalar @{$s}, 1, 'one suggestion in the payload' );

    my $sub = $s->[0];
    is( $sub->{suggestion}->{suggestionid}, $suggestion->suggestionid, 'suggestion id matches' );
    is( $sub->{library}->{branchcode},      $library->branchcode,      'library matches' );
    is( $sub->{biblio}->{biblionumber},     $biblio->biblionumber,     'biblio matches' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );
    ok( $sub->{biblioitem},                 'biblioitem present' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: ILL request notice (ill_request:) emits an ill_requests array entry' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron      = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library     = $builder->build_object( { class => 'Koha::Libraries' } );
    my $biblio      = $builder->build_sample_biblio;
    my $ill_request = $builder->build_object(
        {
            class => 'Koha::ILL::Requests',
            value => {
                borrowernumber => $patron->borrowernumber,
                branchcode     => $library->branchcode,
                biblio_id      => $biblio->biblionumber,
                batch_id       => undef,
            },
        }
    );
    $builder->build_object(
        {
            class => 'Koha::ILL::Request::Attributes',
            value => {
                illrequest_id => $ill_request->illrequest_id,
                type          => 'title',
                value         => 'A requested title',
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\nill_request: " . $ill_request->illrequest_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the request' );

    my $r = $m->{ill_requests};
    is( ref $r, 'ARRAY', 'ill_requests is an array' );
    is( scalar @{$r}, 1, 'one ILL request in the payload' );

    my $sub = $r->[0];
    is( $sub->{ill_request}->{illrequest_id}, $ill_request->illrequest_id, 'ILL request id matches' );
    is( $sub->{library}->{branchcode},        $library->branchcode,        'library matches' );
    is( $sub->{attributes}->{title},          'A requested title',         'request attributes included' );
    is( $sub->{biblio}->{biblionumber},       $biblio->biblionumber,       'biblio matches' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: account receipt notice (credit:) emits a credits array entry' => sub {
    plan tests => 12;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item    = $builder->build_sample_item;
    my $debit   = $builder->build_object(
        {
            class => 'Koha::Account::Lines',
            value => {
                borrowernumber    => $patron->borrowernumber,
                credit_type_code  => undef,
                debit_type_code   => 'OVERDUE',
                itemnumber        => $item->itemnumber,
                amount            => 5,
                amountoutstanding => 0,
                issue_id          => undef,
                old_issue_id      => undef,
                register_id       => undef,
                manager_id        => undef,
            },
        }
    );
    my $credit = $builder->build_object(
        {
            class => 'Koha::Account::Lines',
            value => {
                borrowernumber    => $patron->borrowernumber,
                credit_type_code  => 'WRITEOFF',
                debit_type_code   => undef,
                itemnumber        => undef,
                branchcode        => $library->branchcode,
                amount            => -5,
                amountoutstanding => 0,
                issue_id          => undef,
                old_issue_id      => undef,
                register_id       => undef,
                manager_id        => undef,
            },
        }
    );

    # Only APPLY offsets say which fees the credit paid
    $builder->build_object(
        {
            class => 'Koha::Account::Offsets',
            value => { credit_id => $credit->id, debit_id => undef, type => 'CREATE', amount => -5 },
        }
    );
    $builder->build_object(
        {
            class => 'Koha::Account::Offsets',
            value => { credit_id => $credit->id, debit_id => $debit->id, type => 'APPLY', amount => -5 },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\ncredit: " . $credit->accountlines_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the credit' );

    my $c = $m->{credits};
    is( ref $c, 'ARRAY', 'credits is an array' );
    is( scalar @{$c}, 1, 'one credit in the payload' );

    my $sub = $c->[0];
    is( $sub->{credit}->{accountlines_id}, $credit->accountlines_id, 'credit id matches' );
    is( $sub->{credit_type}->{code},       'WRITEOFF',               'credit type included' );
    is( $sub->{library}->{branchcode},     $library->branchcode,     'library matches' );
    is( scalar @{ $sub->{offsets} }, 1, 'only the APPLY offset is included' );

    my $o = $sub->{offsets}->[0];
    is( $o->{debit}->{accountlines_id}, $debit->accountlines_id, 'paid debit matches' );
    is( $o->{debit_type}->{code},       'OVERDUE',               'debit type included' );
    is( $o->{item}->{itemnumber},       $item->itemnumber,       'item for the debit included' );
    ok( !exists $o->{biblio}->{abstract}, 'biblio abstract scrubbed out' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: recall notice (recall:) emits a recalls array entry' => sub {
    plan tests => 10;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item    = $builder->build_sample_item;
    my $recall  = $builder->build_object(
        {
            class => 'Koha::Recalls',
            value => {
                patron_id         => $patron->borrowernumber,
                biblio_id         => $item->biblionumber,
                item_id           => $item->itemnumber,
                pickup_library_id => $library->branchcode,
                item_level        => 1,
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\nrecall: " . $recall->recall_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the recall' );

    my $r = $m->{recalls};
    is( ref $r, 'ARRAY', 'recalls is an array' );
    is( scalar @{$r}, 1, 'one recall in the payload' );

    my $sub = $r->[0];
    is( $sub->{recall}->{recall_id},          $recall->recall_id,   'recall id matches' );
    is( $sub->{pickup_library}->{branchcode}, $library->branchcode, 'pickup library matches' );
    is( $sub->{biblio}->{biblionumber},       $item->biblionumber,  'biblio matches' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );
    is( $sub->{item}->{itemnumber}, $item->itemnumber, 'item matches' );
    ok( $sub->{biblioitem} && $sub->{itemtype}, 'biblioitem and itemtype present' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: curbside pickup notice (curbside_pickup:) emits a curbside_pickups array entry' => sub {
    plan tests => 8;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron          = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library         = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item            = $builder->build_sample_item;
    my $curbside_pickup = $builder->build_object(
        {
            class => 'Koha::CurbsidePickups',
            value => {
                borrowernumber => $patron->borrowernumber,
                branchcode     => $library->branchcode,
            },
        }
    );
    my $hold = $builder->build_object(
        {
            class => 'Koha::Holds',
            value => {
                borrowernumber => $patron->borrowernumber,
                biblionumber   => $item->biblionumber,
                itemnumber     => $item->itemnumber,
                branchcode     => $library->branchcode,
                found          => 'W',
            },
        }
    );

    # The README template lists the waiting holds through the existing 'holds' key
    my ( $payload, $count ) = _payload_for(
        $plugin, $archive_dir,
        "messagebee: yes\ncurbside_pickup: " . $curbside_pickup->id . "\nholds: " . $hold->reserve_id . ",\n"
    );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in' );

    my $c = $m->{curbside_pickups};
    is( ref $c, 'ARRAY', 'curbside_pickups is an array' );
    is( scalar @{$c}, 1, 'one curbside pickup in the payload' );
    is( $c->[0]->{curbside_pickup}->{id}, $curbside_pickup->id,  'curbside pickup id matches' );
    is( $c->[0]->{library}->{branchcode}, $library->branchcode, 'library matches' );

    is( scalar @{ $m->{holds} }, 1, 'waiting hold sent alongside the pickup' );
    is( $m->{holds}->[0]->{hold}->{reserve_id}, $hold->reserve_id, 'hold id matches' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: article request notice (article_request:) emits an article_requests array entry' => sub {
    plan tests => 10;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron          = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library         = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item            = $builder->build_sample_item;
    my $article_request = $builder->build_object(
        {
            class => 'Koha::ArticleRequests',
            value => {
                borrowernumber => $patron->borrowernumber,
                biblionumber   => $item->biblionumber,
                itemnumber     => $item->itemnumber,
                branchcode     => $library->branchcode,
                debit_id       => undef,
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\narticle_request: " . $article_request->id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the article request' );

    my $ar = $m->{article_requests};
    is( ref $ar, 'ARRAY', 'article_requests is an array' );
    is( scalar @{$ar}, 1, 'one article request in the payload' );

    my $sub = $ar->[0];
    is( $sub->{article_request}->{id}, $article_request->id, 'article request id matches' );
    is( $sub->{library}->{branchcode}, $library->branchcode, 'library matches' );
    is( $sub->{biblio}->{biblionumber}, $item->biblionumber, 'biblio matches' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );
    is( $sub->{item}->{itemnumber}, $item->itemnumber, 'item matches' );
    ok( $sub->{biblioitem} && $sub->{itemtype}, 'biblioitem and itemtype present' );

    $schema->storage->txn_rollback;
};

subtest 'payload parity: booking notice (booking:) emits a bookings array entry' => sub {
    plan tests => 10;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    my $patron  = $builder->build_object( { class => 'Koha::Patrons' } );
    my $library = $builder->build_object( { class => 'Koha::Libraries' } );
    my $item    = $builder->build_sample_item;
    my $booking = $builder->build_object(
        {
            class => 'Koha::Bookings',
            value => {
                patron_id         => $patron->borrowernumber,
                biblio_id         => $item->biblionumber,
                item_id           => $item->itemnumber,
                pickup_library_id => $library->branchcode,
            },
        }
    );

    my ( $payload, $count ) =
        _payload_for( $plugin, $archive_dir, "messagebee: yes\nbooking: " . $booking->booking_id . "\n" );
    is( $count, 1, 'one payload written to the spool' );

    my $m = $payload->{messages}->[0];
    is( $m->{patron}->{borrowernumber}, $patron->borrowernumber, 'patron filled in from the booking' );

    my $bk = $m->{bookings};
    is( ref $bk, 'ARRAY', 'bookings is an array' );
    is( scalar @{$bk}, 1, 'one booking in the payload' );

    my $sub = $bk->[0];
    is( $sub->{booking}->{booking_id},        $booking->booking_id, 'booking id matches' );
    is( $sub->{pickup_library}->{branchcode}, $library->branchcode, 'pickup library matches' );
    is( $sub->{biblio}->{biblionumber},       $item->biblionumber,  'biblio matches' );
    ok( !exists $sub->{biblio}->{abstract}, 'biblio abstract scrubbed out' );
    is( $sub->{item}->{itemnumber}, $item->itemnumber, 'item matches' );
    ok( $sub->{biblioitem} && $sub->{itemtype}, 'biblioitem and itemtype present' );

    $schema->storage->txn_rollback;
};

subtest 'notices pointing at a record the plugin cannot use fail with a reason' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $plugin      = _new_plugin( archive_dir => $archive_dir );

    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub { };
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_async_upload   = sub { };

    my $deleted_suggestion    = $builder->build_object( { class => 'Koha::Suggestions' } );
    my $deleted_suggestion_id = $deleted_suggestion->suggestionid;
    $deleted_suggestion->delete;

    my $missing_suggestion = $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => "messagebee: yes\nsuggestion: $deleted_suggestion_id\n",
                message_transport_type => 'email',
                letter_code            => 'MBFAIL',
            },
        }
    );

    my $debit = $builder->build_object(
        {
            class => 'Koha::Account::Lines',
            value => { credit_type_code => undef, debit_type_code => 'OVERDUE' },
        }
    );
    my $debit_as_credit = $builder->build_object(
        {
            class => 'Koha::Notice::Messages',
            value => {
                status                 => 'pending',
                content                => "messagebee: yes\ncredit: " . $debit->id . "\n",
                message_transport_type => 'email',
                letter_code            => 'MBFAIL',
            },
        }
    );

    local $0 = '/some/cgi-script.pl';
    $plugin->before_send_messages( { type => ['email'], letter_code => ['MBFAIL'] } );

    $missing_suggestion->discard_changes;
    is( $missing_suggestion->status, 'failed', 'notice for a deleted suggestion is marked failed' );
    like(
        $missing_suggestion->failure_code, qr/Suggestion with id $deleted_suggestion_id not found/,
        'failure code says which suggestion was missing'
    );

    $debit_as_credit->discard_changes;
    is( $debit_as_credit->status, 'failed', 'notice pointing at a fee instead of a credit is marked failed' );
    like( $debit_as_credit->failure_code, qr/is not a credit/, 'failure code says the account line is not a credit' );

    my @pending = glob("$archive_dir/pending/*.json");
    my $payload = decode_json( read_file( $pending[0] ) );
    is( scalar @{ $payload->{messages} }, 0, 'nothing from the failed notices reaches the payload' );

    $schema->storage->txn_rollback;
};

# Poll until $predicate is true or $timeout seconds elapse. Used to wait on
# work done by a detached child process.
sub _wait_for {
    my ( $predicate, $timeout ) = @_;
    $timeout //= 15;
    my $deadline = time + $timeout;
    until ( $predicate->() ) {
        return 0 if time > $deadline;
        select( undef, undef, undef, 0.1 );
    }
    return 1;
}

subtest 'real SFTP transport: connect failure leaves files in the spool (no socket mock)' => sub {
    plan tests => 1;
    $schema->storage->txn_begin;

    # A genuine Koha::File::Transport::SFTP pointed at a closed local port.
    # _upload_pending really attempts the connection (nothing is mocked).
    # We drive it through _upload_pending rather than calling connect()
    # directly because on some Koha versions (e.g. 25.11) a failed SFTP
    # operation dies inside core instead of returning falsy; _upload_pending
    # wraps connect in try/catch, so either way the file stays queued.
    my $transport = _new_transport( host => '127.0.0.1', port => 1 );
    my $plugin    = _new_plugin( transport => $transport );

    my $pending_dir = tempdir( CLEANUP => 1 );
    write_file( "$pending_dir/queued.json", '{"messages":[]}' );

    $plugin->_upload_pending( $pending_dir, $pending_dir, _new_logger() );
    ok( -e "$pending_dir/queued.json", 'file left in spool after a real connect failure' );

    $schema->storage->txn_rollback;
};

subtest 'real SFTP transport: end-to-end upload to a live server' => sub {

    # This is the only path that needs a real SFTP server, so it is opt-in.
    # Point it at a throwaway endpoint to exercise connect + put + unlink
    # with nothing mocked.
    plan skip_all =>
        'set MESSAGEBEE_TEST_SFTP_{HOST,USER,PASSWORD} (and optionally _PORT, _DIR) to run the live upload test'
        unless $ENV{MESSAGEBEE_TEST_SFTP_HOST};

    plan tests => 3;
    $schema->storage->txn_begin;

    my $transport = _new_transport(
        host             => $ENV{MESSAGEBEE_TEST_SFTP_HOST},
        port             => $ENV{MESSAGEBEE_TEST_SFTP_PORT} || 22,
        user_name        => $ENV{MESSAGEBEE_TEST_SFTP_USER},
        password         => $ENV{MESSAGEBEE_TEST_SFTP_PASSWORD},
        upload_directory => $ENV{MESSAGEBEE_TEST_SFTP_DIR} || '.',
    );
    my $plugin = _new_plugin( transport => $transport );

    my $pending_dir = tempdir( CLEANUP => 1 );
    my $payload     = '{"messages":[]}';
    write_file( "$pending_dir/msgbee-live-test.json", $payload );

    # Real connect + change into upload_directory + put + unlink. The spool
    # file is only removed when the upload actually succeeds.
    $plugin->_upload_pending( $pending_dir, $pending_dir, _new_logger() );

    ok( !-e "$pending_dir/msgbee-live-test.json", 'spool file removed after a real upload' );

    # Pull the file back from the upload_directory to prove it landed there.
    ok( $transport->connect, 'reconnect to the server' );
    $transport->change_directory( $transport->upload_directory );
    my $roundtrip = "$pending_dir/roundtrip.json";
    $transport->download_file( 'msgbee-live-test.json', $roundtrip );
    $transport->disconnect;
    is( ( -e $roundtrip ? read_file($roundtrip) : '' ), $payload,
        'file is present in the upload_directory with the expected content' );

    $schema->storage->txn_rollback;
};

# Kept last: _async_upload's detached grandchild disconnects the shared DB
# handle, so this test stays out of a transaction and asserts only on the
# filesystem, where the dropped connection can't affect earlier subtests.
subtest '_async_upload forks a detached child that drains the spool' => sub {
    plan tests => 2;

    my $archive_dir = tempdir( CLEANUP => 1 );
    my $pending_dir = "$archive_dir/pending";
    mkdir $pending_dir or die "mkdir $pending_dir: $!";
    write_file( "$pending_dir/queued.json", '{"messages":[]}' );

    my $plugin = Koha::Plugin::Com::ByWaterSolutions::MessageBee->new( { enable_plugins => 1 } );

    # Let the real fork / setsid / double-fork run; stub only the worker so
    # the detached child does observable, DB-free work.
    no warnings 'redefine';
    local *Koha::Plugin::Com::ByWaterSolutions::MessageBee::_upload_pending = sub {
        my ( $self, $pd, $ad, $log ) = @_;
        opendir my $dh, $pd or return;
        my @files = grep { /\.json$/ } readdir $dh;
        closedir $dh;
        unlink "$pd/$_" for @files;
        write_file( "$ad/.async_ran", "ok" );
    };

    $plugin->_async_upload( $pending_dir, $archive_dir, _new_logger() );

    my $ran = _wait_for( sub { -e "$archive_dir/.async_ran" } );

    # The grandchild has finished (it writes the sentinel after disconnecting
    # the shared handle); drop our side so global teardown reconnects cleanly.
    eval { Koha::Database->schema->storage->disconnect };

    ok( $ran, 'detached child executed the upload worker' );
    ok( !-e "$pending_dir/queued.json", 'detached child drained the spool file' );
};
