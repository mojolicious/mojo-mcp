use Mojo::Base -strict, -signatures;

use Test::More;

use Mojo::File qw(curfile);
use lib curfile->sibling('lib')->to_string;

use MCP::Client;
use MCP::Constants qw(METHOD_NOT_FOUND PROTOCOL_VERSION);
use MCPTestServer  qw(test_server);
use Mojo::Promise;
use Mojolicious;
use POSIX qw(WNOHANG);
use Test::Mojo;
use Time::HiRes qw(time);

use constant IS_WINDOWS => $^O eq 'MSWin32';

my @command = ($^X, (map {"-I$_"} @INC), curfile->sibling('apps', 'client_stdio.pl')->to_string);

my $app = Mojolicious->new;
$app->log->level('fatal');
$app->routes->any('/mcp' => test_server->to_action({streaming => 1}));
my $t = Test::Mojo->new($app);

# Signal 0 can still find a process that has already exited on Windows
sub is_running ($pid) { IS_WINDOWS ? waitpid($pid, WNOHANG) == 0 : kill(0, $pid) }

sub text ($result) { $result->{content}[0]{text} }

my %transports = (
  HTTP   => sub (@args) { MCP::Client->new(ua      => $t->ua,      url => '/mcp', @args) },
  Memory => sub (@args) { MCP::Client->new(server  => test_server, @args) },
  Stdio  => sub (@args) { MCP::Client->new(command => \@command,   @args) }
);

for my $name (sort keys %transports) {
  subtest $name => sub {
    plan skip_all => 'set TEST_STDIO to enable this test (developer only!)' if $name eq 'Stdio' && !$ENV{TEST_STDIO};
    my $client = $transports{$name}->();
    isa_ok $client->transport, "MCP::Client::Transport::$name", 'right transport';

    subtest 'Results' => sub {
      is_deeply $client->discover->{supportedVersions}, [PROTOCOL_VERSION], 'supported versions';
      is scalar @{$client->list_tools->{tools}}, 8, 'all tools';
      my $args = {msg => 'I ♥ Perl'};
      is text($client->call_tool('echo', $args)), 'I ♥ Perl', 'right text';
      is_deeply $args, {msg => 'I ♥ Perl'}, 'arguments have not been changed';
      is $client->read_resource('file:///test')->{contents}[0]{text},             'I ♥ MCP', 'right content';
      is $client->send_request($client->build_notification('notifications/foo')), undef,     'no response';
    };

    subtest 'Errors' => sub {
      my $response = $client->send_request($client->build_request('foo'));
      is $response->{error}{code}, METHOD_NOT_FOUND, 'error response';
      eval { $client->get_prompt('fail') };
      like $@, qr/^Error -32603: Internal error at \Q@{[__FILE__]}\E line \d+/, 'right error';
      my $result = $client->call_tool('fail');
      ok $result->{isError}, 'is an error';
      is text($result), "Tool 'fail' failed", 'right message';
      eval { $client->call_tool('missing') };
      isa_ok $@, 'MCP::Client::Exception', 'right exception';
    };

    subtest 'Notifications' => sub {
      my (@notifications, @progress);
      my $cb
        = $client->on(notification => sub ($client, $notification) { push @notifications, $notification->{method} });
      my $result = $client->call_tool('slow', {delay => 0}, {progress => sub (@args) { push @progress, \@args }});
      is text($result), 'slow 0', 'right result';
      is_deeply \@progress,      [[1, 2, 'Step 1'], [2, 2, 'Step 2']], 'right progress';
      is_deeply \@notifications, [('notifications/progress') x 2],     'right notifications';

      @progress = ();
      $client->call_tool('slow', {delay => 0});
      is scalar @notifications, 2, 'no progress requested';
      $client->unsubscribe(notification => $cb);

      eval {
        $client->call_tool('slow', {delay => 0}, {progress => sub (@args) { die "Oops\n" }});
      };
      is $@,                                              "Oops\n", 'exception in callback';
      is text($client->call_tool('echo', {msg => 'ok'})), 'ok',     'still working';
    };

    subtest 'Parallel calls' => sub {
      plan skip_all => 'Requests block on Windows' if IS_WINDOWS && $name eq 'Stdio';
      my (@order, %progress);
      my @promises = map {
        my $delay = $_;
        $client->call_tool_p('slow', {delay => $delay}, {progress => sub (@args) { $progress{$delay}++ }})
          ->then(sub ($result) {
          push @order, text($result);
          });
      } 0.4, 0;
      Mojo::Promise->all(@promises)->wait;
      is_deeply \@order, ['slow 0', 'slow 0.4'], 'right order';
      is_deeply \%progress, {0 => 2, 0.4 => 2}, 'progress for the right call';
    };

    subtest 'Elicitation' => sub {
      eval { $client->call_tool('delete') };
      is $@->code, -32021, 'capability not declared';

      my $polite = $transports{$name}->(elicitation => sub ($client, $params) { {action => 'accept', content => {}} });
      is text($polite->call_tool('delete')), 'accept 1', 'input request answered';
    };

    subtest 'Timeout' => sub {
      plan skip_all => 'Requests block on Windows' if IS_WINDOWS && $name eq 'Stdio';
      my $before = text($client->call_tool('cancelled'));
      eval { $client->call_tool('slow', {delay => 30}, {timeout => 0.1}) };
      isa_ok $@, 'MCP::Client::Exception', 'right exception';
      like $@, qr/^Request timeout at \Q@{[__FILE__]}\E/, 'right error';

      $client->request_timeout(0.1);
      eval { $client->call_tool('slow', {delay => 30}) };
      like $@, qr/^Request timeout/, 'right error';
      is text($client->call_tool('slow', {delay => 0.3}, {timeout => 0})), 'slow 0.3', 'no timeout';
      $client->request_timeout(60);
      is text($client->call_tool('cancelled')), $before + 2, 'server has been told';
    };

    subtest 'Listen' => sub {
      my @messages;
      my $bool = $client->listen(
        {toolsListChanged => \1},
        sub ($message) {
          push @messages, $message->{method};
          $client->call_tool_p('changed') if @messages == 1;
          return @messages < 2;
        }
      );
      is $bool, 1, 'stream closed by callback';
      is_deeply \@messages, ['notifications/subscriptions/acknowledged', 'notifications/tools/list_changed'],
        'right messages';
      is text($client->call_tool('changed')), 0, 'no more subscriptions';
    };
  };
}

SKIP: {
  skip 'set TEST_STDIO to enable this test (developer only!)', 8 unless $ENV{TEST_STDIO};
  my $client = $transports{Stdio}->();

  subtest 'Server is started again' => sub {
    my $pid = text($client->call_tool('pid'));
    is text($client->call_tool('pid')), $pid, 'same process';

    eval { $client->call_tool('quit') };
    like $@, qr/^Connection closed/, 'right error';
    isnt my $new = text($client->call_tool('pid')), $pid, 'new process';

    kill 'KILL', $new;
    waitpid $new, 0;
    isnt text($client->call_tool('pid')), $new, 'new process';
  };

  subtest 'Large messages' => sub {
    my $msg      = 'x' x 1_000_000;
    my @promises = map { $client->call_tool_p('echo', {msg => "$_$msg"}) } 1 .. 3;
    my $results;
    Mojo::Promise->all(@promises)->then(sub (@values) {
      $results = [map { text($_->[0]) } @values];
    })->wait;
    ok $results->[$_ - 1] eq "$_$msg", "right result $_" for 1 .. 3;
  };

  subtest 'Server exits while reading' => sub {
    my $broken = MCP::Client->new(command => [$^X, '-e', 'sysread(STDIN,$b,1)']);
    eval { $broken->call_tool('echo', {msg => 'x' x 1_000_000}) };
    like $@, qr/^Connection closed/, 'right error';
  };

  subtest 'Exit with a pending request' => sub {
    plan skip_all => 'Requests block on Windows' if IS_WINDOWS;
    die "Can't fork: $!" unless defined(my $pid = fork);
    unless ($pid) {
      $client->call_tool_p('slow', {delay => 60});
      exit 23;
    }
    waitpid $pid, 0;
    is $?, 23 << 8, 'exit code has not been changed';
  };

  subtest 'Close' => sub {
    my $pid = text($client->call_tool('pid'));
    $client->transport->close->close;
    ok !is_running($pid), 'process is gone';

    $pid = text($client->call_tool('pid'));
    undef $client;
    ok !is_running($pid), 'process is gone with the client';

    my $stubborn = MCP::Client->new(command => [@command, '--stubborn']);
    $pid = text($stubborn->call_tool('pid'));
    my $before = time;
    undef $stubborn;
    ok !is_running($pid),   'process has been killed';
    ok time - $before < 20, 'reasonable time';
  };

  subtest 'Pending requests' => sub {
    plan skip_all => 'Requests block on Windows' if IS_WINDOWS;
    my $client = $transports{Stdio}->();
    my $err;
    my $promise = $client->call_tool_p('slow', {delay => 60})->catch(sub ($reason) {
      $err = $reason;
    });
    $client->transport->close;
    $promise->wait;
    like $err, qr/^Connection closed/, 'right error';
  };

  subtest 'Fork' => sub {
    plan skip_all => 'Fork is emulated on Windows' if IS_WINDOWS;
    my $client = $transports{Stdio}->();
    my $pid    = text($client->call_tool('pid'));
    die "Can't fork: $!" unless defined(my $child = fork);
    unless ($child) {
      my $new = text($client->call_tool('pid'));
      $client->transport->close;
      POSIX::_exit($new == $pid ? 1 : 0);
    }
    waitpid $child, 0;
    is $?,                              0,    'child has its own server';
    is text($client->call_tool('pid')), $pid, 'server of the parent is still running';
  };

  subtest 'Invalid command' => sub {
    plan skip_all => 'Different on Windows' if IS_WINDOWS;
    eval { MCP::Client->new(command => ['/does/not/exist'])->discover };
    like $@, qr/^Can't start server: /, 'right error';
  };
}

done_testing;
