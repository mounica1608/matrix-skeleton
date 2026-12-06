import * as cdk from 'aws-cdk-lib';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as ses from 'aws-cdk-lib/aws-ses';
import { Construct } from 'constructs';

export interface EmailStackProps extends cdk.StackProps {
  hostedZoneId: string;
  hostedZoneName: string;
  // The only address the SMTP user may send from.
  fromAddress: string;
  smtpUserName: string;
}

/**
 * Amazon SES sending for the domain: the domain identity with Easy DKIM (the three DKIM CNAMEs are
 * created in the hosted zone, so mail passes the domain's DMARC policy) and an IAM user that can only
 * send from `fromAddress`. The user's SMTP password is not created here, so it never lands in
 * CloudFormation: run scripts/create-ses-smtp-credentials.sh after deploying.
 *
 * New SES accounts are in the sandbox (only verified recipients); request production access in the
 * SES console once.
 */
export class EmailStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props: EmailStackProps) {
    super(scope, id, props);

    const hostedZone = route53.HostedZone.fromHostedZoneAttributes(this, 'HostedZone', {
      hostedZoneId: props.hostedZoneId,
      zoneName: props.hostedZoneName,
    });

    const identity = new ses.EmailIdentity(this, 'DomainIdentity', {
      identity: ses.Identity.publicHostedZone(hostedZone),
    });

    const smtpUser = new iam.User(this, 'SmtpUser', { userName: props.smtpUserName });
    smtpUser.addToPolicy(
      new iam.PolicyStatement({
        actions: ['ses:SendRawEmail'],
        resources: [
          cdk.Stack.of(this).formatArn({
            service: 'ses',
            resource: 'identity',
            resourceName: identity.emailIdentityName,
          }),
        ],
        conditions: { StringEquals: { 'ses:FromAddress': props.fromAddress } },
      })
    );

    new cdk.CfnOutput(this, 'SmtpUserName', { value: smtpUser.userName });
    new cdk.CfnOutput(this, 'SmtpHost', { value: `email-smtp.${this.region}.amazonaws.com` });
  }
}
