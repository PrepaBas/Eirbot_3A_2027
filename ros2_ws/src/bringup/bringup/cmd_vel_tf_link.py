import math
import rclpy
from rclpy.node import Node

from geometry_msgs.msg import Twist
from geometry_msgs.msg import TransformStamped
from tf2_ros import TransformBroadcaster


class CmdVelTfLink(Node):

    def __init__(self):
        super().__init__('cmd_vel_tf_link')
        # Robot initial position
        self.x = 0.0
        self.y = 0.0
        self.theta = 0.0
        # linear velocity
        self.vx = 0.0
        # angular velocity
        self.omega = 0.0

        # increase or decrease if you want to change the physics computing timestep
        self.timer_period = 0.05  # seconds
        self.timer = self.create_timer(self.timer_period, self.timer_callback)

        self.subscriber_ = self.create_subscription(
            Twist,
            'cmd_vel',
            self.cmd_vel_callback,
            10)

        self.tf_broadcaster = TransformBroadcaster(self)

    def timer_callback(self):
        dt = self.timer_period

        linear_vel = self.vx
        angular_vel = self.omega

        if abs(angular_vel) < 1e-6:
            # euler integration
            self.x += linear_vel * math.cos(self.theta) * dt
            self.y += linear_vel * math.sin(self.theta) * dt

        else:
            # exact integration
            self.x += (linear_vel / angular_vel) * (math.sin(self.theta + angular_vel * dt) - math.sin(self.theta))
            self.y -= (linear_vel / angular_vel) * (math.cos(self.theta + angular_vel * dt) - math.cos(self.theta))

        self.theta += angular_vel * dt

        transform = TransformStamped()

        transform.header.stamp = self.get_clock().now().to_msg()
        transform.header.frame_id = 'odom'
        transform.child_frame_id = 'base_link'
        transform.transform.translation.x = self.x
        transform.transform.translation.y = self.y
        transform.transform.translation.z = 0.0 # on vole pas mon con

        transform.transform.rotation.x = 0.0
        transform.transform.rotation.y = 0.0
        transform.transform.rotation.z = math.sin(self.theta / 2.0)
        transform.transform.rotation.w = math.cos(self.theta / 2.0)

        self.tf_broadcaster.sendTransform(transform)

    def cmd_vel_callback(self, msg):
        self.vx += msg.linear.x
        self.omega += msg.angular.z

def main(args=None):
    rclpy.init(args=args)

    cmd_vel_tf_link = CmdVelTfLink()

    rclpy.spin(cmd_vel_tf_link)

    cmd_vel_tf_link.destroy_node()
    rclpy.shutdown()


if __name__ == '__main__':
    main()
