#!/usr/bin/perl
# STS credentials, env values and aws --debug security tokens must not reach the log,
# the error message (step summary) or /myJob/configError. All values below are fake.
use strict;
use warnings;
use Test::More;
use File::Temp ();
use FlowPDF::Log;
use FlowPlugin::AWSCLI;

# + / = on purpose: real secrets and session tokens contain them
my %fake = (
    SecretAccessKey => 'FAKE+secret/ACCESS=key+from/assume=role0',
    SessionToken    => 'FAKE+session/TOKEN==from+assume/role+IQoJ=',
    IrsaToken       => 'FAKE+irsa/WEB=identity+token/never=registered',
    EnvValue        => 'FAKE+value/IN=env+field',
    # never in %ENV: IRSA (AssumeRoleWithWebIdentity) and SSO (GetRoleCredentials) results, web identity JWT
    IrsaSecretKey   => 'FAKE+irsa/SECRET=key+from/web=identity',
    IrsaSession     => 'FAKE+irsa/SESSION=token+from/web=identity==',
    WebIdentityJwt  => 'eyJhbGciOiJSUzI1NiJ9.eyJGQUtFIjoiand0In0.FAKE-sig_nature',
    SsoSecretKey    => 'FAKE+sso/SECRET=key+from/role=credentials',
    SsoSession      => 'FAKE+sso/SESSION=token+from/role=credentials==',
    # SSO bearer token (GetRoleCredentials header), SSO OIDC CreateToken body
    SsoBearer       => 'FAKE+sso/BEARER=token+from/cache=file',
    SsoRefresh      => 'FAKE+sso/REFRESH=token+from/cache=file',
    SsoClientSecret => 'FAKE+sso/CLIENT=secret+from/cache=file',
    SsoAccessToken  => 'FAKE+sso/ACCESS=token+from/create=token',
    # command output saved with Output File, and AWS_SESSION_TOKEN set in the Run CLI env field
    OutputSecret    => 'FAKE+secret/STRING=from+secretsmanager',
    EnvSession      => 'FAKE+env/SESSION=token+from/env=field',
);
my $assumeJson = qq/{"Credentials":{"AccessKeyId":"ASIAFAKEFAKEFAKEFAKE","SecretAccessKey":"$fake{SecretAccessKey}","SessionToken":"$fake{SessionToken}"}}/;
# what aws --debug writes to stderr: botocore.auth CanonicalRequest, botocore.endpoint request headers
# and request dict, botocore.parsers response bodies (shapes taken from captures against a fake STS server
# and, for SSO, closed localhost ports)
my $debugStderr = "x-amz-security-token:$fake{SessionToken}\n"
    . "Sending http request: headers={'X-Amz-Security-Token': b'$fake{IrsaToken}', 'X-Amz-Date': b'20261213T000000Z'}\n"
    . "Making request for OperationModel(name=AssumeRoleWithWebIdentity) with params: {'body': {'Action': 'AssumeRoleWithWebIdentity', 'RoleSessionName': 'fake-session', 'WebIdentityToken': '$fake{WebIdentityJwt}'}}\n"
    . "Response body:\nb'<AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials><AccessKeyId>ASIAFAKEIRSAFAKEFAKE</AccessKeyId>"
    . "<SecretAccessKey>$fake{IrsaSecretKey}</SecretAccessKey><SessionToken>$fake{IrsaSession}</SessionToken></Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>'\n"
    . "Response body:\nb'{\"roleCredentials\":{\"accessKeyId\":\"ASIAFAKESSOFAKEFAKE\",\"secretAccessKey\":\"$fake{SsoSecretKey}\",\"sessionToken\":\"$fake{SsoSession}\",\"expiration\":4102444800000}}'\n"
    . "Sending http request: <AWSPreparedRequest method=GET, headers={'x-amz-sso_bearer_token': b'$fake{SsoBearer}', 'User-Agent': b'aws-cli/2'}>\n"
    . "Making request for OperationModel(name=CreateToken) with params: {'body': b'{\"clientId\": \"FAKEclientId\", \"clientSecret\": \"$fake{SsoClientSecret}\", \"refreshToken\": \"$fake{SsoRefresh}\", \"grantType\": \"refresh_token\"}'}\n"
    . "Response body:\nb'{\"accessToken\":\"$fake{SsoAccessToken}\",\"expiresIn\":28800,\"tokenType\":\"Bearer\"}'\n"
    . "SignedHeaders=host;x-amz-date;x-amz-security-token, Signature=0000\n"
    . "Unable to use credentials $fake{SecretAccessKey} $fake{SessionToken}\n";

{   package Stub;
    sub new { my ($class, %a) = @_; bless {%a}, $class }
    our $AUTOLOAD;
    sub AUTOLOAD { my $s = shift; (my $n = $AUTOLOAD) =~ s/.*:://; return if $n eq 'DESTROY';
        # getStdout etc. read the plain field, like FlowPDF::Component::CLI::ExecutionResult
        my $v = exists $s->{$n} ? $s->{$n} : $s->{lcfirst substr($n, 3)}; ref $v eq 'CODE' ? $v->($s, @_) : $v }
}

# Runs $method at TRACE (default authType sts: the 1st command is sts assume-role, the next returns $result)
sub runPlugin {
    my ($method, $p, $result, $authType) = @_;
    $authType //= 'sts';
    my %params = (cliPath => 'aws', authType => $authType, region => 'us-east-1', debugLevel => 2,
        roleArn => 'arn:aws:iam::000000000000:role/fake',
        credential => Stub->new(getUserName => 'AKIAFAKEFAKEFAKEFAKE', getSecretValue => 'FAKEstaticSECRET'));
    my $config = Stub->new(
        getParameter         => sub { defined $params{$_[1]} ? Stub->new(getValue => $params{$_[1]}) : undef },
        getRequiredParameter => sub { ref $params{$_[1]} ? $params{$_[1]} : Stub->new(getValue => $params{$_[1]}) },
        isParameterExists    => sub { 0 },
    );
    my $calls = 0;
    my $cli = Stub->new(
        newCommand => sub { Stub->new(addArguments => 1) },
        # logs like FlowPDF::Component::CLI::runCommand
        runCommand => sub { logInfo('Running command: aws sts get-caller-identity');
            $authType eq 'sts' && !$calls++ ? result(0, $assumeJson, '') : $result },
    );
    my %props;
    my $sr = Stub->new(setOutputParameter => 1, setJobStepSummary => 1, apply => 1,
        setOutcomeProperty => sub { $props{$_[1]} = $_[2] });

    no warnings qw/redefine once/;
    local *FlowPlugin::AWSCLI::getContext = sub { Stub->new(getConfigValues => $config) };
    local *FlowPlugin::AWSCLI::_cli = sub { $cli };
    local @ENV{qw/AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN/};
    local $ENV{COMMANDER_JOBID} = 1;
    delete @ENV{qw/AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN/};

    my $log = '';
    open my $save, '>&', \*STDOUT or die;
    close STDOUT; open STDOUT, '>', \$log or die;
    my $ok = eval { bless({}, 'FlowPlugin::AWSCLI')->$method($p, $sr); 1 };
    my $err = $ok ? '' : "$@";
    close STDOUT; open STDOUT, '>&', $save or die;
    return ($log, $err, \%props);
}

sub result { my ($code, $out, $errText) = @_;
    Stub->new(code => $code, stdout => $out, stderr => $errText) }

sub noFake {
    my ($text, $where) = @_;
    for my $k (sort keys %fake) {
        unlike($text, qr/\Q$fake{$k}\E/, "$where has no $k");
    }
}

FlowPDF::Log::setLogLevel(2);

# first, so that no earlier case has registered the mask patterns yet (they are global)
my ($log3, $err3, $props) = runPlugin('checkConnection', {}, result(255, '', $debugStderr));
like($err3, qr/Failed to execute sts get-caller-identity: code 255/, 'checkConnection dies on code 255');
like($err3, qr/X-Amz-Date/, 'checkConnection error keeps the rest of stderr');
like($err3, qr/SignedHeaders=host;x-amz-date;x-amz-security-token, Signature=0000/, 'checkConnection error keeps SignedHeaders');
like($err3, qr{<SecretAccessKey>\[PROTECTED\]</SecretAccessKey><SessionToken>\[PROTECTED\]</SessionToken>}, 'checkConnection error masks only the XML values');
like($err3, qr/"clientId": "FAKEclientId", "clientSecret": "\[PROTECTED\]", "refreshToken": "\[PROTECTED\]", "grantType": "refresh_token"/, 'checkConnection error masks only the CreateToken secrets');
noFake("$log3$err3" . ($props->{'/myJob/configError'} // ''), 'checkConnection log, error and configError');

# `aws configure export-credentials` prints the credentials on stdout
my ($log) = runPlugin('runCLI', { serviceName => 'configure', arguments => 'export-credentials', env => "MY_API_TOKEN=$fake{EnvValue}" },
    result(0, $assumeJson, $debugStderr));
like($log, qr/\[PROTECTED\]/, 'runCLI log has masked values');
noFake($log, 'runCLI log');

my ($log2, $err) = runPlugin('runCLI', { serviceName => 'sts', arguments => 'get-caller-identity' }, result(255, '', $debugStderr));
like($err, qr/Failed to execute command: code 255/, 'runCLI dies on code 255');
like($err, qr/X-Amz-Date/, 'runCLI error keeps the rest of stderr');
noFake("$log2$err", 'runCLI failure log and error');

# basic auth sets no AWS_SESSION_TOKEN: an empty mask pattern would mangle every log line
my ($log4) = runPlugin('runCLI', { serviceName => 'sts', arguments => 'get-caller-identity' }, result(0, '{}', ''), 'basic');
like($log4, qr/^Running command: aws sts get-caller-identity$/m, 'basic auth log keeps "Running command:" unchanged');


# Output File: the output (e.g. SecretString of secretsmanager get-secret-value) must not reach the log
my (undef, $outFile) = File::Temp::tempfile(UNLINK => 1);
my ($log5) = runPlugin('runCLI', { serviceName => 'secretsmanager', arguments => 'get-secret-value', outputFile => $outFile },
    result(0, qq/{"SecretString":"$fake{OutputSecret}"}/, ''), 'basic');
like($log5, qr/'stdout' => '\[not logged, Output File is set\]'/, 'Output File: debug dump does not show stdout');
noFake($log5, 'Output File log');

# AWS_SESSION_TOKEN from the Run CLI env field is set after wrapAuth and must still be masked
my ($log6) = runPlugin('runCLI', { serviceName => 'configure', arguments => 'export-credentials', env => "AWS_SESSION_TOKEN=$fake{EnvSession}" },
    result(0, qq/{"Token":"$fake{EnvSession}"}/, ''), 'basic');
like($log6, qr/^Response: \{"Token":"\[PROTECTED\]"\}$/m, 'env session token masked in the INFO Response line');
like($log6, qr/'stdout' => '\{"Token":"\[PROTECTED\]"\}'/, 'env session token masked in the debug dump');
noFake($log6, 'Run CLI env session token log');


# Run Script: the response is logged through the logger, so registered secrets are masked
my ($log7) = runPlugin('runScript', { script => 'my $c = $self->wrapAuth(); $ENV{AWS_SESSION_TOKEN}' }, result(0, '', ''));
like($log7, qr/^Response: \[PROTECTED\]$/m, 'Run Script response is masked');
noFake($log7, 'Run Script log');

# Run Script without wrapAuth: AWS secrets from the agent environment or set by the script itself
my $rsToken = 'FAKE+runscript/SESSION=token+no/wrapAuth';
my ($log8) = runPlugin('runScript', { script => qq/\$ENV{AWS_SESSION_TOKEN} = '$rsToken'; \$ENV{AWS_SESSION_TOKEN}/ }, result(0, '', ''));
like($log8, qr/^Response: \[PROTECTED\]$/m, 'Run Script without wrapAuth: response is masked');
unlike($log8, qr/\Q$rsToken\E/, 'Run Script without wrapAuth: log has no session token');

done_testing();
