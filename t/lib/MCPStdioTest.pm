package MCPStdioTest;
use Mojo::Base -base, -signatures;

use Carp       qw(croak);
use IPC::Run   qw(finish pump start timeout);
use Mojo::JSON qw(decode_json encode_json);
use MCP::Client;

has client => sub { MCP::Client->new };

sub notify ($self, $method, $params) { return $self->write($self->client->build_notification($method, $params)) }

sub output ($self) { return $self->{stdout} }

sub read_line ($self) {
  $self->{timeout}->start(60);
  pump $self->{run} until $self->{stdout} =~ s/^(.*)\n//;
  return eval { decode_json($1) };
}

sub request ($self, $method, $params) {
  my $request  = $self->send_request($method, $params);
  my $response = $self->read_line;
  croak 'Response does not belong to the request' unless ($response->{id} // '') eq $request->{id};
  return $response;
}

sub run ($self, @command) {
  $self->{run} = start(\@command, \$self->{stdin}, \$self->{stdout}, \$self->{stderr}, $self->{timeout} = timeout(60));
}

sub send ($self, $request) { return $self->write($request)->read_line }

sub send_request ($self, $method, $params) {
  my $request = $self->client->build_request($method, $params);
  $self->write($request);
  return $request;
}

sub stop ($self) {
  return undef unless $self->{run};
  finish($self->{run}) or croak "Command returned: $?";
  delete $self->{run};
  return 1;
}

sub write ($self, $message, $eol = "\n") { return $self->write_raw(encode_json($message) . $eol) }

sub write_raw ($self, $bytes) {
  $self->{timeout}->start(60);
  $self->{stdin} .= $bytes;
  return $self;
}

1;
